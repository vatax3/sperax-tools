import Foundation
import HealthKit

/// Ecriture des seances dans Sante.
///
/// Raison d'etre de l'app : l'app officielle SPX Fitness ne demande la permission
/// d'ecriture que sur la categorie « Exercices ». Elle enregistre donc un
/// HKWorkout, mais aucun echantillon independant de pas ou de distance — d'ou des
/// totaux quotidiens qui ignorent les seances de tapis. Ici on demande en plus
/// stepCount et distanceWalkingRunning, et on ecrit des HKQuantitySample horodates
/// palier par palier, qui eux alimentent bien les totaux du jour.
@MainActor
final class HealthStore: ObservableObject {

    enum Status: Equatable {
        case unavailable, needsAuthorization, authorized, denied(String)
    }

    @Published private(set) var status: Status = .needsAuthorization
    @Published private(set) var lastSaveMessage: String?
    /// Pas du jour lus dans Sante (de 00h00 jusqu'a maintenant, ou jusqu'au
    /// debut de la seance en cours pour eviter tout double comptage).
    @Published private(set) var todayBaseSteps: Int?

    /// L'iPhone compte deja les pas via son podometre quand on le porte. Ecrire
    /// en plus les pas du tapis peut donc les compter en double si le telephone
    /// est en poche. Desactivable pour cette raison.
    @Published var writeSteps = UserDefaults.standard.object(forKey: "reglages.ecrirePas") as? Bool ?? true {
        didSet { UserDefaults.standard.set(writeSteps, forKey: "reglages.ecrirePas") }
    }
    @Published var writeDistance = UserDefaults.standard.object(forKey: "reglages.ecrireDistance") as? Bool ?? true {
        didSet { UserDefaults.standard.set(writeDistance, forKey: "reglages.ecrireDistance") }
    }

    /// Non prive : l'import de l'historique vit dans HistoryImport.swift.
    let store = HKHealthStore()

    private var shareTypes: Set<HKSampleType> {
        var s: Set<HKSampleType> = [HKObjectType.workoutType()]
        s.insert(HKQuantityType(.activeEnergyBurned))
        s.insert(HKQuantityType(.distanceWalkingRunning))
        s.insert(HKQuantityType(.stepCount))
        s.insert(HKQuantityType(.heartRate))   // recue de l'Apple Watch
        return s
    }

    /// Les seances et les echantillons existants sont lus pour l'import de
    /// l'historique : reperer les seances de l'app officielle, et surtout
    /// savoir ce qui est deja couvert pour ne rien compter deux fois.
    private var readTypes: Set<HKObjectType> {
        [HKQuantityType(.height), HKQuantityType(.bodyMass),
         HKObjectType.workoutType(),
         HKQuantityType(.distanceWalkingRunning), HKQuantityType(.stepCount)]
    }

    // MARK: Autorisation

    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else { status = .unavailable; return }
        do {
            try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
            // requestAuthorization reussit meme si l'utilisateur refuse : on verifie
            // explicitement ce qui est reellement partageable.
            let refused = shareTypes.filter { store.authorizationStatus(for: $0) != .sharingAuthorized }
            status = refused.isEmpty ? .authorized
                : .denied(refused.map { readableName($0) }.sorted().joined(separator: ", "))
        } catch {
            status = .denied(error.localizedDescription)
        }
    }

    private func readableName(_ t: HKSampleType) -> String {
        switch t {
        case HKObjectType.workoutType(): return "Exercices"
        case HKQuantityType(.stepCount): return "Pas"
        case HKQuantityType(.distanceWalkingRunning): return "Distance"
        case HKQuantityType(.activeEnergyBurned): return "Énergie active"
        case HKQuantityType(.heartRate): return "Fréquence cardiaque"
        default: return t.identifier
        }
    }

    /// Pre-remplit taille et masse depuis Sante, pour que pas et calories partent
    /// de valeurs justes plutot que de defauts arbitraires.
    func loadBodyMetrics() async -> (heightMeters: Double?, bodyMassKg: Double?) {
        async let h = mostRecent(HKQuantityType(.height), unit: .meter())
        async let m = mostRecent(HKQuantityType(.bodyMass), unit: .gramUnit(with: .kilo))
        return (await h, await m)
    }

    private func mostRecent(_ type: HKQuantityType, unit: HKUnit) async -> Double? {
        await withCheckedContinuation { cont in
            let sort = [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]
            let q = HKSampleQuery(sampleType: type, predicate: nil, limit: 1, sortDescriptors: sort) { _, samples, _ in
                cont.resume(returning: (samples?.first as? HKQuantitySample)?.quantity.doubleValue(for: unit))
            }
            store.execute(q)
        }
    }

    /// Lit le cumul dedoublonne de pas du jour dans Apple Sante.
    /// Pendant une seance, passer `until: recorder.startDate` : Sante ne
    /// contient pas encore la seance en cours, et remplacera ce creneau a
    /// l'enregistrement ; on obtient ainsi un apercu exact sans doublon.
    func refreshTodaySteps(until cutoff: Date? = nil) async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let startOfDay = Calendar.current.startOfDay(for: Date())
        let end = cutoff ?? Date()
        guard end > startOfDay else { todayBaseSteps = 0; return }
        let predicate = HKQuery.predicateForSamples(withStart: startOfDay, end: end,
                                                    options: .strictStartDate)
        let steps: Int = await withCheckedContinuation { cont in
            let q = HKStatisticsQuery(
                quantityType: HKQuantityType(.stepCount),
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, stats, _ in
                let v = stats?.sumQuantity()?.doubleValue(for: .count()) ?? 0
                cont.resume(returning: Int(v.rounded()))
            }
            store.execute(q)
        }
        todayBaseSteps = steps
    }

    // MARK: Ecriture

    /// `deviceSteps` : total compte par le capteur du tapis, 0 s'il n'a rien
    /// rapporte. HealthKit veut des echantillons horodates, or le tapis ne donne
    /// qu'un cumul : on le repartit entre les paliers au prorata de leur
    /// distance. Les totaux du jour sont donc justes, seule la repartition
    /// intra-seance est approchee.
    func save(start: Date, end: Date, segments: [Segment],
              stepLength: Double, bodyMass: Double, deviceSteps: Int,
              heartRates: [HeartRateSample] = []) async {
        guard !segments.isEmpty else {
            lastSaveMessage = "Séance vide, rien à enregistrer."
            return
        }
        let totalMeters = segments.reduce(0) { $0 + $1.meters }
        let config = HKWorkoutConfiguration()
        config.activityType = .walking
        config.locationType = .indoor

        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
        var samples: [HKSample] = []

        // Repartition des pas au prorata de la distance par reste cumule :
        // garantit que la somme des echantillons HealthKit egale exactement
        // `deviceSteps` (au lieu d'accumuler des erreurs d'arrondi).
        let exactSteps = Self.distributeSteps(segments: segments,
                                              totalMeters: totalMeters,
                                              deviceSteps: deviceSteps,
                                              stepLength: stepLength)

        for (i, seg) in segments.enumerated() {
            let energy = seg.kcal(bodyMassKg: bodyMass)
            if energy > 0 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.activeEnergyBurned),
                    quantity: HKQuantity(unit: .kilocalorie(), doubleValue: energy),
                    start: seg.start, end: seg.end))
            }
            if writeDistance, seg.meters > 0 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.distanceWalkingRunning),
                    quantity: HKQuantity(unit: .meter(), doubleValue: seg.meters),
                    start: seg.start, end: seg.end))
            }
            if writeSteps, exactSteps[i] >= 1 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.stepCount),
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(exactSteps[i])),
                    start: seg.start, end: seg.end))
            }
        }

        // Frequence cardiaque relayee par la montre : la seance de la montre est
        // abandonnee (pour ne pas doubler celle-ci), ses mesures vivent donc ici.
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let canWriteHR = store.authorizationStatus(for: HKQuantityType(.heartRate)) == .sharingAuthorized
        for hr in heartRates where canWriteHR {
            samples.append(HKQuantitySample(
                type: HKQuantityType(.heartRate),
                quantity: HKQuantity(unit: bpm, doubleValue: hr.bpm),
                start: hr.date, end: hr.date))
        }

        do {
            try await builder.beginCollection(at: start)
            if !samples.isEmpty { try await builder.addSamples(samples) }
            try await builder.endCollection(at: end)
            _ = try await builder.finishWorkout()

            let km = segments.reduce(0) { $0 + $1.meters } / 1000
            lastSaveMessage = String(format: "Enregistré : %.2f km, %d échantillons.",
                                     km, samples.count)
        } catch {
            lastSaveMessage = "Échec de l'enregistrement : \(error.localizedDescription)"
        }
    }

    /// Methode de repartition au plus fort reste (Hamilton) :
    /// la somme des entiers retournes vaut exactement `targetTotal`.
    static func distributeSteps(segments: [Segment], totalMeters: Double,
                                deviceSteps: Int, stepLength: Double) -> [Int] {
        guard !segments.isEmpty else { return [] }
        let useDevice = deviceSteps > 0 && totalMeters > 0
        let raw: [Double] = segments.map { seg in
            useDevice ? Double(deviceSteps) * seg.meters / totalMeters
                      : seg.steps(stepLengthMeters: stepLength)
        }
        let targetTotal = useDevice ? deviceSteps : Int(raw.reduce(0, +).rounded())
        var floors = raw.map { Int(floor($0)) }
        let remainder = max(0, targetTotal - floors.reduce(0, +))
        if remainder > 0 {
            let order = raw.indices.sorted { (raw[$0] - floor(raw[$0])) > (raw[$1] - floor(raw[$1])) }
            for idx in order.prefix(remainder) { floors[idx] += 1 }
        }
        return floors
    }
}

import Foundation
import HealthKit

struct HeartRateZone: Identifiable, Equatable {
    let id: Int       // 1...5
    let name: String
    let minBpm: Int
    let maxBpm: Int
}

/// Profil physiologique lu dans Apple Sante (age, sexe, FC au repos) :
/// sert aux zones cardio Karvonen et aux calories Keytel.
struct HealthProfile: Equatable {
    var ageYears: Int?
    var biologicalSex: HKBiologicalSex?
    var restingHeartRate: Double?

    /// FC maximale estimee (formule de Tanaka : 208 - 0,7 * age).
    var maxHeartRate: Double? {
        ageYears.map { max(130, 208.0 - 0.7 * Double($0)) }
    }

    /// 5 zones cardio par la methode de Karvonen (reserve cardiaque).
    var zones: [HeartRateZone] {
        guard let maxHR = maxHeartRate else { return [] }
        let rest = restingHeartRate ?? 60
        let reserve = max(40, maxHR - rest)
        func bpm(_ pct: Double) -> Int { Int((rest + reserve * pct).rounded()) }
        return [
            HeartRateZone(id: 1, name: "Z1 Récupération", minBpm: bpm(0.50), maxBpm: bpm(0.60)),
            HeartRateZone(id: 2, name: "Z2 Endurance",    minBpm: bpm(0.60), maxBpm: bpm(0.70)),
            HeartRateZone(id: 3, name: "Z3 Tempo",        minBpm: bpm(0.70), maxBpm: bpm(0.80)),
            HeartRateZone(id: 4, name: "Z4 Seuil",        minBpm: bpm(0.80), maxBpm: bpm(0.90)),
            HeartRateZone(id: 5, name: "Z5 Max",          minBpm: bpm(0.90), maxBpm: Int(maxHR.rounded())),
        ]
    }

    var zone2: HeartRateZone? { zones.first { $0.id == 2 } }
}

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
    /// Profil cardio (age, sexe, FC au repos) lu dans Apple Sante.
    @Published private(set) var profile = HealthProfile()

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
         HKQuantityType(.restingHeartRate), HKQuantityType(.heartRate),
         HKCharacteristicType(.dateOfBirth), HKCharacteristicType(.biologicalSex),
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

    /// Pre-remplit taille, masse et profil cardio (age, sexe, FC au repos)
    /// depuis Apple Sante.
    func loadBodyMetrics() async -> (heightMeters: Double?, bodyMassKg: Double?) {
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        async let h = mostRecent(HKQuantityType(.height), unit: .meter())
        async let m = mostRecent(HKQuantityType(.bodyMass), unit: .gramUnit(with: .kilo))
        async let restHR = mostRecent(HKQuantityType(.restingHeartRate), unit: bpmUnit)

        var age: Int?
        if let dob = try? store.dateOfBirthComponents(),
           let birthDate = Calendar.current.date(from: dob) {
            age = Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year
        }
        let sex = (try? store.biologicalSex())?.biologicalSex

        profile = HealthProfile(ageYears: age, biologicalSex: sex, restingHeartRate: await restHR)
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

    /// Lit les mesures de frequence cardiaque deja presentes dans Apple Sante
    /// sur un creneau donne (ex. synchronisees par Fitbit Air via Google Health
    /// ou Apple Watch sans partage BLE en direct).
    func fetchHeartRates(from start: Date, to end: Date) async -> [HeartRateSample] {
        guard HKHealthStore.isHealthDataAvailable(), end > start else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: HKQuantityType(.heartRate),
                                  predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: sort) { _, samples, _ in
                let out = (samples as? [HKQuantitySample] ?? []).map {
                    HeartRateSample(date: $0.startDate,
                                    bpm: $0.quantity.doubleValue(for: bpmUnit))
                }
                cont.resume(returning: out)
            }
            store.execute(q)
        }
    }

    // MARK: Ecriture

    /// `deviceSteps` : total compte par le capteur du tapis, 0 s'il n'a rien
    /// rapporte. HealthKit veut des echantillons horodates, or le tapis ne donne
    /// qu'un cumul : on le repartit entre les paliers au prorata de leur
    /// distance. Les totaux du jour sont donc justes, seule la repartition
    /// intra-seance est approchee.
    ///
    /// `allSegments` inclut les pauses (`mph == 0`) pour generer les vrais
    /// evenements `.pause` / `.resume` dans l'app Forme.
    func save(start: Date, end: Date, segments: [Segment], allSegments: [Segment] = [],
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

        var usedKeytel = false
        for (i, seg) in segments.enumerated() {
            let segHR = heartRates.filter { $0.date >= seg.start && $0.date <= seg.end }
            let energy: Double
            if !segHR.isEmpty,
               let avgHR = Optional(segHR.reduce(0) { $0 + $1.bpm } / Double(segHR.count)),
               let keytel = Self.keytelActiveKcal(avgBpm: avgHR,
                                                  durationSeconds: seg.duration,
                                                  bodyMassKg: bodyMass,
                                                  ageYears: profile.ageYears,
                                                  sex: profile.biologicalSex),
               keytel > 0 {
                energy = keytel
                usedKeytel = true
            } else {
                energy = seg.kcal(bodyMassKg: bodyMass)
            }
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

        // Frequence cardiaque relayee par la montre ou le capteur BLE.
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let canWriteHR = store.authorizationStatus(for: HKQuantityType(.heartRate)) == .sharingAuthorized
        for hr in heartRates where canWriteHR {
            samples.append(HKQuantitySample(
                type: HKQuantityType(.heartRate),
                quantity: HKQuantity(unit: bpm, doubleValue: hr.bpm),
                start: hr.date, end: hr.date))
        }

        // Evenements pause / reprise + metadonnees pour l'app Forme (et Strava).
        let events = Self.pauseEvents(from: allSegments, workoutStart: start, workoutEnd: end)
        let metadata = Self.workoutMetadata(segments: segments, totalMeters: totalMeters)

        do {
            try await builder.beginCollection(at: start)
            if !samples.isEmpty { try await builder.addSamples(samples) }
            if !events.isEmpty { try await builder.addWorkoutEvents(events) }
            try await builder.addMetadata(metadata)
            try await builder.endCollection(at: end)
            _ = try await builder.finishWorkout()

            let km = totalMeters / 1000
            let suffix = usedKeytel ? " (kcal cardio)" : ""
            lastSaveMessage = String(format: "Enregistré : %.2f km, %d échantillons%@.",
                                     km, samples.count, suffix)
        } catch {
            lastSaveMessage = "Échec de l'enregistrement : \(error.localizedDescription)"
        }
    }

    /// Depense active (kcal) via Keytel (2005) moins le metabolisme de repos
    /// (~1 MET = 3,5 * masse / 200 kcal/min). Nil si age ou pouls manquent.
    static func keytelActiveKcal(avgBpm: Double, durationSeconds: TimeInterval,
                                 bodyMassKg: Double, ageYears: Int?,
                                 sex: HKBiologicalSex?) -> Double? {
        guard let age = ageYears, avgBpm > 40, durationSeconds > 0 else { return nil }
        let mins = durationSeconds / 60
        let a = Double(age)
        let malePerMin = (-55.0969 + 0.6309 * avgBpm + 0.1988 * bodyMassKg + 0.2017 * a) / 4.184
        let femalePerMin = (-20.4022 + 0.4472 * avgBpm - 0.1263 * bodyMassKg + 0.074 * a) / 4.184
        let grossPerMin: Double
        switch sex {
        case .male: grossPerMin = malePerMin
        case .female: grossPerMin = femalePerMin
        default: grossPerMin = (malePerMin + femalePerMin) / 2
        }
        let restingPerMin = 3.5 * bodyMassKg / 200.0
        return max(0, grossPerMin - restingPerMin) * mins
    }

    /// Genere les paires `.pause` / `.resume` pour chaque pause reelle entre
    /// deux paliers en mouvement.
    static func pauseEvents(from allSegments: [Segment],
                            workoutStart: Date, workoutEnd: Date) -> [HKWorkoutEvent] {
        guard let firstMoving = allSegments.firstIndex(where: { $0.mph > 0 && $0.duration > 0 }),
              let lastMoving = allSegments.lastIndex(where: { $0.mph > 0 && $0.duration > 0 }),
              firstMoving < lastMoving else { return [] }

        // Fusionne les paliers consecutifs a 0 mph (ex. apres restauration).
        var pauses: [(Date, Date)] = []
        for seg in allSegments[firstMoving...lastMoving] where seg.mph == 0 && seg.duration > 0 {
            let s = max(seg.start, workoutStart)
            let e = min(seg.end, workoutEnd)
            guard e > s else { continue }
            if let last = pauses.last, s.timeIntervalSince(last.1) <= 1 {
                pauses[pauses.count - 1].1 = max(last.1, e)
            } else {
                pauses.append((s, e))
            }
        }

        var events: [HKWorkoutEvent] = []
        for (s, e) in pauses where e.timeIntervalSince(s) >= 2 {
            events.append(HKWorkoutEvent(type: .pause,
                                         dateInterval: DateInterval(start: s, duration: 0),
                                         metadata: nil))
            events.append(HKWorkoutEvent(type: .resume,
                                         dateInterval: DateInterval(start: e, duration: 0),
                                         metadata: nil))
        }
        return events
    }

    /// Metadonnees standard de seance interieure (allure moyenne/max, METs).
    static func workoutMetadata(segments: [Segment], totalMeters: Double) -> [String: Any] {
        var meta: [String: Any] = [HKMetadataKeyIndoorWorkout: true]
        let activeDuration = segments.reduce(0) { $0 + $1.duration }
        guard activeDuration > 0, totalMeters > 0 else { return meta }
        let speedUnit = HKUnit.meter().unitDivided(by: .second())
        let avgMps = totalMeters / activeDuration
        meta[HKMetadataKeyAverageSpeed] = HKQuantity(unit: speedUnit, doubleValue: avgMps)
        if let maxMph = segments.map(\.mph).max(), maxMph > 0 {
            meta[HKMetadataKeyMaximumSpeed] = HKQuantity(unit: speedUnit,
                                                         doubleValue: maxMph * 1609.344 / 3600)
        }
        let avgMets = (3.5 + 0.1 * (avgMps * 60)) / 3.5
        let metsUnit = HKUnit.kilocalorie()
            .unitDivided(by: .gramUnit(with: .kilo))
            .unitDivided(by: .hour())
        meta[HKMetadataKeyAverageMETs] = HKQuantity(unit: metsUnit, doubleValue: avgMets)
        return meta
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

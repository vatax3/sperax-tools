import Foundation
import HealthKit

/// Une seance passee, ecrite dans Sante par l'app officielle, a laquelle il
/// manque tout ou partie des echantillons qui alimentent les totaux du jour.
///
/// L'app officielle enregistre un `HKWorkout` avec sa distance et ses calories,
/// mais aucun `HKQuantitySample` independant : la seance est visible dans
/// « Exercices » sans jamais compter dans les totaux quotidiens.
///
/// La detection compare des **quantites**, pas de simples presences. Tester
/// l'existence d'un echantillon chevauchant la seance ecartait presque tout :
/// le podometre de l'iPhone enregistre des pas en continu, et quelques pas
/// parasites en debut ou fin de seance suffisaient a la declarer complete. On
/// mesure donc ce qui est deja la, et on ne propose que le manque.
struct ImportCandidate: Identifiable {
    let id: UUID
    let start: Date
    let end: Date
    let sourceName: String
    let workoutMeters: Double
    let kcal: Double
    /// Deduits de la distance : le `HKWorkout` ne porte pas de compte de pas, et
    /// la telemetrie du tapis n'est plus consultable pour ces seances passees.
    let estimatedSteps: Int
    /// Ce que Sante contient deja sur l'intervalle, toutes sources confondues.
    let existingMeters: Double
    let existingSteps: Int

    var duration: TimeInterval { end.timeIntervalSince(start) }
    var missingMeters: Double { max(0, workoutMeters - existingMeters) }
    var missingSteps: Int { max(0, estimatedSteps - existingSteps) }

    /// Une marge de 5 % evite de proposer un import pour un residu d'arrondi.
    private static let tolerance = 0.05
    var distanceComplete: Bool {
        workoutMeters <= 0 || missingMeters <= workoutMeters * Self.tolerance
    }
    var stepsComplete: Bool {
        estimatedSteps <= 0 || Double(missingSteps) <= Double(estimatedSteps) * Self.tolerance
    }
    var isCovered: Bool { distanceComplete && stepsComplete }

    /// En mode force, on reecrit la seance entiere sans tenir compte de
    /// l'existant — au risque assume de doubler des totaux.
    func metersToWrite(force: Bool) -> Double {
        force ? workoutMeters : (distanceComplete ? 0 : missingMeters)
    }
    func stepsToWrite(force: Bool) -> Int {
        force ? estimatedSteps : (stepsComplete ? 0 : missingSteps)
    }
    func isUseful(force: Bool) -> Bool {
        metersToWrite(force: force) > 0 || stepsToWrite(force: force) > 0
    }
}

extension HealthStore {

    /// Marque les echantillons issus de l'import, pour pouvoir les distinguer
    /// plus tard de ceux d'une seance pilotee en direct.
    static var importMetadata: [String: Any] { ["SperaxWalkImport": 1] }

    /// Supprime tous les echantillons de distance et de pas ecrits par cette
    /// app. HealthKit n'autorise a effacer que ses propres donnees : celles de
    /// l'app officielle, du podometre ou saisies a la main ne sont pas
    /// touchees. C'est le moyen de revenir a un etat propre apres un import
    /// qui a fait des doublons.
    func deleteOwnDistanceAndSteps() async -> (deleted: Int, error: String?) {
        var total = 0
        for type in [HKQuantityType(.distanceWalkingRunning), HKQuantityType(.stepCount)] {
            let p = HKQuery.predicateForObjects(from: HKSource.default())
            let r: (Int, String?) = await withCheckedContinuation { cont in
                store.deleteObjects(of: type, predicate: p) { _, count, error in
                    cont.resume(returning: (count, error?.localizedDescription))
                }
            }
            total += r.0
            if let e = r.1, !e.contains("No objects") { return (total, e) }
        }
        return (total, nil)
    }

    /// Recense les seances importables. Ne modifie rien.
    ///
    /// Chaque seance demande deux interrogations de Sante : en serie, une
    /// centaine de seances rendait l'ecran interminable. Elles partent donc en
    /// parallele.
    func scanImportable(stepLength: Double) async -> [ImportCandidate] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        let workouts = await pastWorkouts()
        return await withTaskGroup(of: ImportCandidate?.self) { group in
            for w in workouts {
                let meters = distanceMeters(of: w)
                guard meters > 0 else { continue }   // sans distance, rien a deduire
                let kcal = energyKcal(of: w)
                group.addTask { [self] in
                    async let m = sum(HKQuantityType(.distanceWalkingRunning), unit: .meter(),
                                      from: w.startDate, to: w.endDate)
                    async let s = sum(HKQuantityType(.stepCount), unit: .count(),
                                      from: w.startDate, to: w.endDate)
                    return await ImportCandidate(
                        id: w.uuid,
                        start: w.startDate, end: w.endDate,
                        sourceName: w.sourceRevision.source.name,
                        workoutMeters: meters,
                        kcal: kcal,
                        estimatedSteps: stepLength > 0 ? Int((meters / stepLength).rounded()) : 0,
                        existingMeters: m,
                        existingSteps: Int(s.rounded()))
                }
            }
            var out: [ImportCandidate] = []
            for await c in group { if let c { out.append(c) } }
            return out.sorted { $0.start > $1.start }
        }
    }

    /// Ecrit les echantillons manquants des seances retenues, en une seule fois.
    /// Rend le nombre d'echantillons ecrits, ou le message d'erreur.
    func importHistory(_ candidates: [ImportCandidate],
                       force: Bool) async -> (written: Int, error: String?) {
        var samples: [HKSample] = []
        for c in candidates {
            let m = c.metersToWrite(force: force)
            if m > 0 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.distanceWalkingRunning),
                    quantity: HKQuantity(unit: .meter(), doubleValue: m),
                    start: c.start, end: c.end,
                    metadata: Self.importMetadata))
            }
            let s = c.stepsToWrite(force: force)
            if s > 0 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.stepCount),
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(s)),
                    start: c.start, end: c.end,
                    metadata: Self.importMetadata))
            }
        }
        guard !samples.isEmpty else { return (0, nil) }
        do {
            try await save(samples)          // un seul appel pour tout le lot
            return (samples.count, nil)
        } catch {
            return (0, error.localizedDescription)
        }
    }

    // MARK: Acces HealthKit

    private func pastWorkouts() async -> [HKWorkout] {
        await withCheckedContinuation { cont in
            let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]
            let q = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: nil,
                                  limit: 300, sortDescriptors: sort) { _, samples, _ in
                cont.resume(returning: (samples as? [HKWorkout]) ?? [])
            }
            store.execute(q)
        }
    }

    /// Total deja present sur l'intervalle. Un echantillon a cheval sur une
    /// borne est compte entierement : l'estimation penche donc vers « deja
    /// couvert », ce qui protege du double comptage.
    private func sum(_ type: HKQuantityType, unit: HKUnit,
                     from: Date, to: Date) async -> Double {
        await withCheckedContinuation { cont in
            let p = HKQuery.predicateForSamples(withStart: from, end: to, options: [])
            let q = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: p,
                                      options: .cumulativeSum) { _, stats, _ in
                cont.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit) ?? 0)
            }
            store.execute(q)
        }
    }

    /// La distance vit soit dans les statistiques de la seance, soit — pour les
    /// seances ecrites par les apps plus anciennes — dans son total.
    private func distanceMeters(of w: HKWorkout) -> Double {
        if let s = w.statistics(for: HKQuantityType(.distanceWalkingRunning))?.sumQuantity() {
            return s.doubleValue(for: .meter())
        }
        return legacyTotalDistance(w)?.doubleValue(for: .meter()) ?? 0
    }

    private func energyKcal(of w: HKWorkout) -> Double {
        if let s = w.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity() {
            return s.doubleValue(for: .kilocalorie())
        }
        return legacyTotalEnergy(w)?.doubleValue(for: .kilocalorie()) ?? 0
    }

    @available(iOS, deprecated: 18.0,
               message: "seul acces pour les seances ecrites avant iOS 18")
    private func legacyTotalDistance(_ w: HKWorkout) -> HKQuantity? { w.totalDistance }

    @available(iOS, deprecated: 18.0,
               message: "seul acces pour les seances ecrites avant iOS 18")
    private func legacyTotalEnergy(_ w: HKWorkout) -> HKQuantity? { w.totalEnergyBurned }

    private func save(_ samples: [HKSample]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.save(samples) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }
}

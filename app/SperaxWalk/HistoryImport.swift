import Foundation
import HealthKit

/// Une seance passee, ecrite dans Sante par l'app officielle, a laquelle il
/// manque tout ou partie des echantillons qui alimentent les totaux du jour.
///
/// L'app officielle enregistre un `HKWorkout` avec sa distance et ses calories,
/// mais aucun `HKQuantitySample` independant : la seance est visible dans
/// « Exercices » sans jamais compter dans les totaux quotidiens.
///
/// Le dedoublonnage ne regarde que **nos propres** echantillons, et non toutes
/// les sources. Sante n'additionne pas les sources : sur un intervalle donne il
/// n'en retient qu'une, la plus prioritaire, et ignore les autres. Soustraire ce
/// que le podometre de l'iPhone avait compte revenait donc a n'ecrire qu'une
/// fraction du total, qui remplacait ensuite entierement la valeur de l'iPhone —
/// faux dans les deux sens.
///
/// La bonne cible est donc : que la somme de *nos* echantillons sur l'intervalle
/// vaille exactement le total de la seance. Sante fait le reste, a condition que
/// SperaxWalk soit prioritaire sur l'iPhone pour les pas et la distance.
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
    /// Ce que cette app a deja ecrit sur l'intervalle. Les echantillons d'une
    /// meme source, eux, s'additionnent : on complete jusqu'au total voulu.
    let ownMeters: Double
    let ownSteps: Int

    var duration: TimeInterval { end.timeIntervalSince(start) }
    var missingMeters: Double { max(0, workoutMeters - ownMeters) }
    var missingSteps: Int { max(0, estimatedSteps - ownSteps) }

    /// Une marge de 5 % evite de proposer un import pour un residu d'arrondi.
    private static let tolerance = 0.05
    var distanceComplete: Bool {
        workoutMeters <= 0 || missingMeters <= workoutMeters * Self.tolerance
    }
    var stepsComplete: Bool {
        estimatedSteps <= 0 || Double(missingSteps) <= Double(estimatedSteps) * Self.tolerance
    }
    var isCovered: Bool { distanceComplete && stepsComplete }

    /// En reecriture, nos echantillons de la seance sont d'abord effaces : il
    /// faut donc reecrire le total, pas le complement.
    func metersToWrite(rewrite: Bool) -> Double {
        rewrite ? workoutMeters : (distanceComplete ? 0 : missingMeters)
    }
    func stepsToWrite(rewrite: Bool) -> Int {
        rewrite ? estimatedSteps : (stepsComplete ? 0 : missingSteps)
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
                    async let m = ownSum(HKQuantityType(.distanceWalkingRunning), unit: .meter(),
                                         from: w.startDate, to: w.endDate)
                    async let s = ownSum(HKQuantityType(.stepCount), unit: .count(),
                                         from: w.startDate, to: w.endDate)
                    return await ImportCandidate(
                        id: w.uuid,
                        start: w.startDate, end: w.endDate,
                        sourceName: w.sourceRevision.source.name,
                        workoutMeters: meters,
                        kcal: kcal,
                        estimatedSteps: stepLength > 0 ? Int((meters / stepLength).rounded()) : 0,
                        ownMeters: m,
                        ownSteps: Int(s.rounded()))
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
                       rewrite: Bool) async -> (written: Int, error: String?) {
        if rewrite {
            // Les echantillons d'une meme source s'additionnent : sans effacer
            // les notres d'abord, reecrire le total le doublerait.
            for c in candidates {
                await deleteOwn(HKQuantityType(.distanceWalkingRunning),
                                from: c.start, to: c.end)
                await deleteOwn(HKQuantityType(.stepCount), from: c.start, to: c.end)
            }
        }
        var samples: [HKSample] = []
        for c in candidates {
            let m = c.metersToWrite(rewrite: rewrite)
            if m > 0 {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.distanceWalkingRunning),
                    quantity: HKQuantity(unit: .meter(), doubleValue: m),
                    start: c.start, end: c.end,
                    metadata: Self.importMetadata))
            }
            let s = c.stepsToWrite(rewrite: rewrite)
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

    /// Ce que *cette app* a deja ecrit sur l'intervalle. Les autres sources ne
    /// comptent pas : Sante n'en retient qu'une par intervalle, la prioritaire.
    private func ownSum(_ type: HKQuantityType, unit: HKUnit,
                        from: Date, to: Date) async -> Double {
        await withCheckedContinuation { cont in
            let q = HKStatisticsQuery(quantityType: type,
                                      quantitySamplePredicate: ownPredicate(from: from, to: to),
                                      options: .cumulativeSum) { _, stats, _ in
                cont.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit) ?? 0)
            }
            store.execute(q)
        }
    }

    private func deleteOwn(_ type: HKQuantityType, from: Date, to: Date) async {
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
            store.deleteObjects(of: type, predicate: ownPredicate(from: from, to: to)) { _, n, _ in
                cont.resume(returning: n)
            }
        }
    }

    private func ownPredicate(from: Date, to: Date) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: from, end: to, options: []),
            HKQuery.predicateForObjects(from: HKSource.default())])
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

import Foundation
import HealthKit

/// Une seance passee, ecrite dans Sante par l'app officielle, a laquelle il
/// manque les echantillons qui alimentent les totaux du jour.
///
/// L'app officielle enregistre un `HKWorkout` avec sa distance et ses calories,
/// mais aucun `HKQuantitySample` independant : la seance est visible dans
/// « Exercices » sans jamais compter dans les totaux quotidiens. L'import comble
/// ce trou a posteriori.
struct ImportCandidate: Identifiable {
    let id: UUID
    let start: Date
    let end: Date
    let sourceName: String
    let meters: Double
    /// Deduits de la distance : le `HKWorkout` ne porte pas de compte de pas, et
    /// la telemetrie du tapis n'existe plus pour ces seances passees.
    let estimatedSteps: Int
    /// Des echantillons de ce type existent deja sur l'intervalle, quelle qu'en
    /// soit la source — seance deja importee, marche saisie a la main, ou
    /// podometre de l'iPhone qui tournait dans la poche.
    let hasDistance: Bool
    let hasSteps: Bool

    var duration: TimeInterval { end.timeIntervalSince(start) }
    var willWriteDistance: Bool { !hasDistance && meters > 0 }
    var willWriteSteps: Bool { !hasSteps && estimatedSteps > 0 }
    var isUseful: Bool { willWriteDistance || willWriteSteps }

    var summary: String {
        var parts: [String] = []
        if willWriteDistance { parts.append(String(format: "%.2f km", meters / 1000)) }
        if willWriteSteps { parts.append("\(estimatedSteps) pas") }
        return parts.isEmpty ? "rien a ajouter" : "ajoute " + parts.joined(separator: " + ")
    }

    /// Ce qui est deja couvert, pour que l'ecran d'import l'explique plutot que
    /// de simplement omettre la ligne.
    var skipped: String? {
        switch (hasDistance, hasSteps) {
        case (true, true): return "deja complete"
        case (true, false): return "distance deja presente"
        case (false, true): return "pas deja comptes (podometre ou saisie manuelle)"
        case (false, false): return nil
        }
    }
}

extension HealthStore {

    /// Recense les seances importables. Ne modifie rien.
    func scanImportable(stepLength: Double) async -> [ImportCandidate] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        var out: [ImportCandidate] = []
        for w in await pastWorkouts() {
            // Nos propres seances portent deja leurs echantillons : elles seront
            // ecartees par les tests ci-dessous, inutile de les traiter a part.
            let meters = distanceMeters(of: w)
            guard meters > 0 else { continue }
            let hasD = await hasSamples(HKQuantityType(.distanceWalkingRunning),
                                        from: w.startDate, to: w.endDate)
            let hasS = await hasSamples(HKQuantityType(.stepCount),
                                        from: w.startDate, to: w.endDate)
            out.append(ImportCandidate(
                id: w.uuid,
                start: w.startDate, end: w.endDate,
                sourceName: w.sourceRevision.source.name,
                meters: meters,
                estimatedSteps: stepLength > 0 ? Int((meters / stepLength).rounded()) : 0,
                hasDistance: hasD, hasSteps: hasS))
        }
        return out
    }

    /// Ecrit les echantillons manquants des seances retenues.
    @discardableResult
    func importHistory(_ candidates: [ImportCandidate]) async -> String {
        var samples: [HKSample] = []
        for c in candidates {
            if c.willWriteDistance {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.distanceWalkingRunning),
                    quantity: HKQuantity(unit: .meter(), doubleValue: c.meters),
                    start: c.start, end: c.end))
            }
            if c.willWriteSteps {
                samples.append(HKQuantitySample(
                    type: HKQuantityType(.stepCount),
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(c.estimatedSteps)),
                    start: c.start, end: c.end))
            }
        }
        guard !samples.isEmpty else { return "Rien a importer." }
        do {
            try await save(samples)
            return "Importé : \(candidates.count) séance(s), \(samples.count) échantillons."
        } catch {
            return "Échec de l'import : \(error.localizedDescription)"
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

    /// Y a-t-il deja au moins un echantillon de ce type sur l'intervalle,
    /// toutes sources confondues.
    private func hasSamples(_ type: HKQuantityType, from: Date, to: Date) async -> Bool {
        await withCheckedContinuation { cont in
            let p = HKQuery.predicateForSamples(withStart: from, end: to, options: [])
            let q = HKSampleQuery(sampleType: type, predicate: p,
                                  limit: 1, sortDescriptors: nil) { _, samples, _ in
                cont.resume(returning: !(samples ?? []).isEmpty)
            }
            store.execute(q)
        }
    }

    /// La distance vit soit dans les statistiques de la seance, soit — pour les
    /// seances ecrites par les apps plus anciennes — dans son total.
    private func distanceMeters(of w: HKWorkout) -> Double {
        let type = HKQuantityType(.distanceWalkingRunning)
        if let s = w.statistics(for: type)?.sumQuantity() {
            return s.doubleValue(for: .meter())
        }
        return legacyTotalDistance(w)?.doubleValue(for: .meter()) ?? 0
    }

    @available(iOS, deprecated: 18.0,
               message: "totalDistance est le seul acces pour les seances ecrites avant iOS 18")
    private func legacyTotalDistance(_ w: HKWorkout) -> HKQuantity? { w.totalDistance }

    private func save(_ samples: [HKSample]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.save(samples) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }
}

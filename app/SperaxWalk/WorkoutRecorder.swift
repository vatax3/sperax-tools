import Foundation

/// Un palier de vitesse constante. La seance est une suite de paliers, ce qui
/// permet d'ecrire dans HealthKit des echantillons horodates plutot qu'un seul
/// total en fin de seance.
struct Segment: Identifiable {
    let id = UUID()
    let start: Date
    var end: Date
    let mph: Double

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
    var metersPerMinute: Double { mph * 1609.344 / 60 }
    var meters: Double { metersPerMinute * duration / 60 }

    /// Depense energetique *nette* (hors metabolisme de repos), equation ACSM de
    /// marche sans inclinaison :
    ///   VO2 (ml/kg/min) = 3,5 + 0,1 x vitesse(m/min)
    /// On retranche les 3,5 de repos, car HealthKit attend une energie *active* :
    ///   kcal/min = (VO2 - 3,5) x masse / 200 = vitesse(m/min) x masse / 2000
    func kcal(bodyMassKg: Double) -> Double {
        metersPerMinute * bodyMassKg / 2000 * (duration / 60)
    }

    func steps(stepLengthMeters: Double) -> Double {
        stepLengthMeters > 0 ? meters / stepLengthMeters : 0
    }
}

/// Accumule la seance a partir des changements de vitesse pilotes par l'app.
///
/// L'app connait la vitesse puisque c'est elle qui la commande : distance et
/// calories sont donc integrees ici, sans dependre de la telemetrie du tapis
/// (dont le format reste non decode).
@MainActor
final class WorkoutRecorder: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var segments: [Segment] = []
    @Published private(set) var now = Date()

    /// Longueur de pas en metres. Le tapis ne compte pas les pas : ils sont
    /// deduits de la distance, donc ce reglage conditionne directement leur
    /// justesse. Defaut derive de la taille (0,415 x taille pour la marche).
    @Published var stepLength: Double = 0.415 * 1.70
    @Published var bodyMass: Double = 70

    private(set) var startDate: Date?
    private var ticker: Timer?

    // MARK: Totaux

    var duration: TimeInterval {
        guard let s = startDate else { return 0 }
        return (isRunning ? now : segments.last?.end ?? now).timeIntervalSince(s)
    }
    var meters: Double { segments.reduce(0) { $0 + $1.meters } }
    var kcal: Double { segments.reduce(0) { $0 + $1.kcal(bodyMassKg: bodyMass) } }
    var steps: Double { segments.reduce(0) { $0 + $1.steps(stepLengthMeters: stepLength) } }
    var currentSpeed: Double { isRunning ? (segments.last?.mph ?? 0) : 0 }

    /// Paliers en mouvement uniquement — les pauses ne produisent pas
    /// d'echantillon HealthKit.
    var movingSegments: [Segment] { segments.filter { $0.mph > 0 && $0.duration > 0 } }

    // MARK: Cycle de vie

    func start() {
        guard !isRunning else { return }
        segments = []
        startDate = Date()
        now = Date()
        isRunning = true
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.now = Date()
                self.closeCurrentSegment(at: self.now)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    /// Termine la seance et rend les paliers a ecrire dans HealthKit.
    @discardableResult
    func finish() -> (start: Date, end: Date, segments: [Segment])? {
        guard isRunning, let s = startDate else { return nil }
        let end = Date()
        closeCurrentSegment(at: end)
        isRunning = false
        ticker?.invalidate()
        ticker = nil
        return (s, end, movingSegments)
    }

    /// A brancher sur TreadmillController.onSpeedChange.
    func speedChanged(to mph: Double) {
        guard isRunning else { return }
        let t = Date()
        closeCurrentSegment(at: t)
        guard segments.last?.mph != mph else { return }
        segments.append(Segment(start: t, end: t, mph: mph))
    }

    private func closeCurrentSegment(at t: Date) {
        guard !segments.isEmpty else { return }
        segments[segments.count - 1].end = t
    }
}

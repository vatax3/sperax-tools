import Foundation

/// Un palier de vitesse constante. La seance est une suite de paliers, ce qui
/// permet d'ecrire dans HealthKit des echantillons horodates plutot qu'un seul
/// total en fin de seance.
struct Segment: Identifiable, Codable {
    var id = UUID()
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
/// calories sont donc integrees ici. Les pas, eux, viennent du capteur du tapis.
///
/// La seance est ecrite sur disque a chaque changement : une marche longue peut
/// durer plus que ce qu'iOS laisse vivre a l'app en arriere-plan, et un
/// redemarrage ne doit pas la perdre.
@MainActor
final class WorkoutRecorder: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var segments: [Segment] = []
    @Published private(set) var now = Date()

    /// Longueur de pas en metres, utilisee seulement en repli : le tapis compte
    /// lui-meme les pas, mais s'il n'en rapporte aucun (liaison coupee, modele
    /// sans capteur) ils sont deduits de la distance.
    /// Defaut derive de la taille (0,415 x taille pour la marche).
    ///
    /// Persistee : la valeur mesuree adoptee dans les reglages doit survivre au
    /// relancement, l'import de l'historique en depend.
    @Published var stepLength: Double =
        UserDefaults.standard.object(forKey: Keys.stepLength) as? Double ?? 0.415 * 1.70 {
        didSet { UserDefaults.standard.set(stepLength, forKey: Keys.stepLength) }
    }
    @Published var bodyMass: Double =
        UserDefaults.standard.object(forKey: Keys.bodyMass) as? Double ?? 70 {
        didSet { UserDefaults.standard.set(bodyMass, forKey: Keys.bodyMass) }
    }

    private enum Keys {
        static let stepLength = "reglages.longueurPas"
        static let bodyMass = "reglages.masse"
    }

    /// Vrai si une longueur de pas a deja ete retenue : elle prime alors sur
    /// l'estimation depuis la taille.
    var hasSavedStepLength: Bool { UserDefaults.standard.object(forKey: Keys.stepLength) != nil }

    /// Pas comptes par le capteur du tapis depuis le debut de la seance.
    @Published private(set) var deviceSteps: Int = 0
    /// Le tapis remet son compteur a zero a chaque arret (commande 0x0015/0x00),
    /// et il repart de zero a la reconnexion : on cumule les increments plutot
    /// que de lire un total.
    private var lastRawSteps: UInt16?

    private(set) var startDate: Date?
    private var ticker: Timer?

    // MARK: Totaux

    var duration: TimeInterval {
        guard let s = startDate else { return 0 }
        return (isRunning ? now : segments.last?.end ?? now).timeIntervalSince(s)
    }
    var meters: Double { segments.reduce(0) { $0 + $1.meters } }
    var kcal: Double { segments.reduce(0) { $0 + $1.kcal(bodyMassKg: bodyMass) } }
    var currentSpeed: Double { isRunning ? (segments.last?.mph ?? 0) : 0 }

    /// Pas deduits de la distance — le repli quand le tapis n'en rapporte pas.
    var derivedSteps: Double { segments.reduce(0) { $0 + $1.steps(stepLengthMeters: stepLength) } }

    /// Longueur de pas reellement observee : l'app connait la distance
    /// parcourue, et le tapis compte les vrais pas. Le rapport des deux donne la
    /// mesure, sans passer par l'estimation a partir de la taille. Elle sert a
    /// calibrer le repli, et surtout l'import de l'historique, ou les pas ne
    /// peuvent qu'etre deduits.
    ///
    /// Sous 200 pas la mesure est trop bruitee (demarrage, arret) pour valoir
    /// quoi que ce soit.
    var measuredStepLength: Double? {
        guard deviceSteps >= 200, meters > 0 else { return nil }
        return meters / Double(deviceSteps)
    }
    /// Pas retenus pour la seance : ceux du capteur des qu'il en donne.
    var steps: Double { deviceSteps > 0 ? Double(deviceSteps) : derivedSteps }
    var stepsAreFromDevice: Bool { deviceSteps > 0 }

    /// Paliers en mouvement uniquement — les pauses ne produisent pas
    /// d'echantillon HealthKit.
    var movingSegments: [Segment] { segments.filter { $0.mph > 0 && $0.duration > 0 } }

    // MARK: Cycle de vie

    /// `currentSpeed` : vitesse reelle du tapis au demarrage. S'il tourne deja,
    /// le premier palier s'ouvre tout de suite au lieu d'attendre un changement
    /// de vitesse.
    func start(currentSpeed: Double = 0) {
        guard !isRunning else { return }
        segments = []
        deviceSteps = 0
        lastRawSteps = nil
        startDate = Date()
        now = Date()
        isRunning = true
        if currentSpeed > 0 { segments.append(Segment(start: now, end: now, mph: currentSpeed)) }
        startTicker()
        persist()
    }

    /// Avance l'horloge de la seance. Appele par le `Timer` au premier plan, et
    /// par chaque trame de telemetrie : en arriere-plan le `Timer` ne se
    /// declenche plus, et sans cela la distance resterait figee (Live Activity
    /// comprise) jusqu'au prochain changement de vitesse.
    func tick() {
        guard isRunning, Date().timeIntervalSince(now) >= 1 else { return }
        now = Date()
        closeCurrentSegment(at: now)
        persist()
    }

    private func startTicker() {
        ticker?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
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
        clearPersisted()
        return (s, end, movingSegments)
    }

    /// A brancher sur TreadmillController.onTelemetry.
    ///
    /// Le compteur du tapis est un 16 bits qui repart de zero a l'arret : toute
    /// baisse est traitee comme une remise a zero, et la nouvelle valeur compte
    /// alors pour un increment complet.
    func stepsReported(_ raw: UInt16) {
        guard isRunning else { lastRawSteps = raw; return }
        defer { lastRawSteps = raw }
        guard let last = lastRawSteps else { return }   // 1re trame : simple reference
        guard raw != last else { return }
        deviceSteps += raw >= last ? Int(raw - last) : Int(raw)
        persist()
    }

    /// A brancher sur TreadmillController.onSpeedChange.
    func speedChanged(to mph: Double) {
        guard isRunning else { return }
        let t = Date()
        closeCurrentSegment(at: t)
        defer { persist() }
        guard segments.last?.mph != mph else { return }
        segments.append(Segment(start: t, end: t, mph: mph))
    }

    private func closeCurrentSegment(at t: Date) {
        guard !segments.isEmpty else { return }
        segments[segments.count - 1].end = t
    }

    // MARK: Persistance

    /// Une marche longue depasse ce qu'iOS garantit a une app en arriere-plan :
    /// meme reveillee par le Bluetooth, elle peut etre tuee. La seance est donc
    /// ecrite sur disque et rechargee au demarrage, sinon tout repart a zero.
    private struct Saved: Codable {
        let startDate: Date
        let segments: [Segment]
        let deviceSteps: Int
    }

    private static let key = "session.enCours"

    private func persist() {
        guard isRunning, let s = startDate else { return }
        let snapshot = Saved(startDate: s, segments: segments, deviceSteps: deviceSteps)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    private func clearPersisted() {
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    /// A appeler au lancement. Reprend une seance interrompue par une
    /// terminaison de l'app.
    ///
    /// Le temps pendant lequel l'app etait morte est **perdu** : on ne peut pas
    /// savoir si le tapis a continue de tourner. Le dernier palier reste donc
    /// borne a son dernier horodatage connu, et l'accumulation reprend
    /// maintenant — mieux vaut sous-estimer que d'inventer de la distance.
    func restoreIfNeeded() {
        guard !isRunning,
              let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              !saved.segments.isEmpty else { return }
        startDate = saved.startDate
        segments = saved.segments
        deviceSteps = saved.deviceSteps
        lastRawSteps = nil          // le compteur du tapis a pu repartir de zero
        now = Date()
        isRunning = true
        // La marche a pu s'arreter pendant l'interruption : on repart a l'arret,
        // le prochain changement de vitesse ouvrira un nouveau palier.
        segments.append(Segment(start: Date(), end: Date(), mph: 0))
        startTicker()
    }
}

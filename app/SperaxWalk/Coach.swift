import Foundation
import UIKit
import UserNotifications

/// Programme : une suite de paliers de vitesse enchaines automatiquement.
struct WalkProgram: Identifiable, Hashable, Codable {
    struct Stage: Identifiable, Hashable, Codable {
        var id: UUID = UUID()
        var minutes: Double
        var mph: Double

        init(id: UUID = UUID(), minutes: Double, mph: Double) {
            self.id = id
            self.minutes = minutes
            self.mph = mph
        }
    }

    var id: String
    var name: String
    var stages: [Stage]
    var isCustom: Bool = false

    var duration: TimeInterval { stages.reduce(0) { $0 + $1.minutes * 60 } }

    /// Vitesses dans la plage testee du RM01 (0,2 - 3,8 mph).
    static let presets: [WalkProgram] = [
        WalkProgram(id: "progressif", name: "Progressif 20 min", stages: [
            .init(minutes: 5, mph: 1.5), .init(minutes: 5, mph: 2.0),
            .init(minutes: 5, mph: 2.5), .init(minutes: 5, mph: 1.8),
        ]),
        WalkProgram(id: "intervalles", name: "Intervalles 30 min", stages:
            [.init(minutes: 5, mph: 1.8)]
            + Array(repeating: [Stage(minutes: 2, mph: 3.0), Stage(minutes: 2, mph: 2.0)],
                    count: 5).flatMap { $0 }
            + [.init(minutes: 5, mph: 1.5)]),
        WalkProgram(id: "endurance", name: "Endurance 45 min", stages: [
            .init(minutes: 5, mph: 1.8), .init(minutes: 35, mph: 2.6), .init(minutes: 5, mph: 1.8),
        ]),
        WalkProgram(id: "bureau", name: "Bureau 60 min", stages: [.init(minutes: 60, mph: 1.6)]),
    ]
}

/// Objectif de seance.
enum WalkGoal: Hashable {
    case none
    case minutes(Int)
    case km(Double)
    case steps(Int)

    var label: String {
        switch self {
        case .none: return "Aucun"
        case .minutes(let m): return "\(m) min"
        case .km(let k): return String(format: "%.1f km", k)
        case .steps(let s): return "\(s) pas"
        }
    }
}

/// Action declenchee quand l'objectif de seance est atteint.
enum GoalAction: String, CaseIterable, Identifiable {
    case notifyOnly = "Notifier seulement"
    case cooldown = "Ralentir (retour au calme)"
    case pause = "Mettre en pause"

    var id: String { rawValue }
}

/// Deroule le programme, surveille l'objectif et asservit eventuellement la
/// vitesse sur une zone de frequence cardiaque cible.
///
/// Il avance sur chaque trame de telemetrie (via `AppModel`), pas sur un
/// `Timer` : il doit continuer ecran eteint. L'horloge du programme ne tourne
/// que quand le tapis avance — une pause suspend le programme.
@MainActor
final class Coach: ObservableObject {
    @Published var program: WalkProgram?
    @Published var goal: WalkGoal = .none
    @Published var goalAction: GoalAction {
        didSet { UserDefaults.standard.set(goalAction.rawValue, forKey: Keys.goalAction) }
    }

    /// Programmes personnalises crees par l'utilisateur.
    @Published private(set) var customPrograms: [WalkProgram] = []

    /// Mode Zone cardio cible : ajuste la vitesse par pas de +/- 0,1 mph pour
    /// maintenir le pouls entre `hrZoneMin` et `hrZoneMax`.
    @Published var hrZoneEnabled: Bool = false
    @Published var hrZoneMin: Int {
        didSet { UserDefaults.standard.set(hrZoneMin, forKey: Keys.hrMin) }
    }
    @Published var hrZoneMax: Int {
        didSet { UserDefaults.standard.set(hrZoneMax, forKey: Keys.hrMax) }
    }
    @Published private(set) var hrZoneStatus: String?

    @Published private(set) var programElapsed: TimeInterval = 0
    @Published private(set) var stageIndex: Int?
    @Published private(set) var programDone = false
    @Published private(set) var goalProgress: Double = 0
    @Published private(set) var goalReached = false

    private var lastTick: Date?
    private var lastHRAdjust = Date.distantPast

    private enum Keys {
        static let customPrograms = "coach.programmesPerso"
        static let goalAction = "coach.actionObjectif"
        static let hrMin = "coach.zoneCardioMin"
        static let hrMax = "coach.zoneCardioMax"
    }

    init() {
        let rawAction = UserDefaults.standard.string(forKey: Keys.goalAction)
        goalAction = rawAction.flatMap(GoalAction.init(rawValue:)) ?? .notifyOnly
        hrZoneMin = UserDefaults.standard.object(forKey: Keys.hrMin) as? Int ?? 115
        hrZoneMax = UserDefaults.standard.object(forKey: Keys.hrMax) as? Int ?? 130
        if let data = UserDefaults.standard.data(forKey: Keys.customPrograms),
           let saved = try? JSONDecoder().decode([WalkProgram].self, from: data) {
            customPrograms = saved
        }
    }

    var allPrograms: [WalkProgram] { WalkProgram.presets + customPrograms }

    func saveCustomProgram(_ p: WalkProgram) {
        var copy = p
        copy.isCustom = true
        if let idx = customPrograms.firstIndex(where: { $0.id == copy.id }) {
            customPrograms[idx] = copy
        } else {
            customPrograms.append(copy)
        }
        persistCustomPrograms()
    }

    func deleteCustomProgram(id: String) {
        customPrograms.removeAll { $0.id == id }
        if program?.id == id { program = nil }
        persistCustomPrograms()
    }

    private func persistCustomPrograms() {
        guard let data = try? JSONEncoder().encode(customPrograms) else { return }
        UserDefaults.standard.set(data, forKey: Keys.customPrograms)
    }

    var currentStage: WalkProgram.Stage? {
        guard let p = program, let i = stageIndex, i < p.stages.count else { return nil }
        return p.stages[i]
    }

    /// Temps restant dans le palier en cours.
    var stageRemaining: TimeInterval? {
        guard let p = program, let i = stageIndex, i < p.stages.count else { return nil }
        let end = p.stages[...i].reduce(0) { $0 + $1.minutes * 60 }
        return max(0, end - programElapsed)
    }

    func sessionStarted() {
        programElapsed = 0
        stageIndex = nil
        programDone = false
        goalProgress = 0
        goalReached = false
        hrZoneStatus = nil
        lastTick = nil
        lastHRAdjust = Date.distantPast
    }

    func sessionEnded() {
        stageIndex = nil
        hrZoneStatus = nil
        lastTick = nil
    }

    /// `beltSpeed` : vitesse reelle du tapis ; `heartRate` : pouls courant (Watch ou BLE).
    func tick(recorder: WorkoutRecorder, beltSpeed: Double, heartRate: Double?,
              setSpeed: (Double) -> Void, pause: () -> Void) {
        guard recorder.isRunning else { return }
        let now = Date()
        // L'ecart est borne : apres une suspension de l'app, on ne rattrape pas
        // des minutes de programme d'un coup.
        let dt = lastTick.map { min(now.timeIntervalSince($0), 2) } ?? 0
        lastTick = now

        if let p = program, !programDone, !p.stages.isEmpty {
            if stageIndex == nil {
                stageIndex = 0
                setSpeed(p.stages[0].mph)                       // lance le programme
            } else if beltSpeed > 0 {
                programElapsed += dt
            }
            var acc: TimeInterval = 0
            let i = p.stages.firstIndex { acc += $0.minutes * 60; return programElapsed < acc }
            if let i, i != stageIndex {
                stageIndex = i
                setSpeed(p.stages[i].mph)
                Notifier.post("Palier \(i + 1)/\(p.stages.count)",
                              "Vitesse : \(Units.speed(p.stages[i].mph, kmh: Units.useKmh))")
            } else if i == nil {
                programDone = true
                stageIndex = nil
                pause()
                Notifier.post("Programme terminé", "\(p.name) — bravo !")
            }
        }

        // Asservissement Zone cardio cible (uniquement si aucun programme de paliers ne pilote)
        if hrZoneEnabled, program == nil, beltSpeed > 0 {
            if let bpm = heartRate {
                let lo = Double(min(hrZoneMin, hrZoneMax))
                let hi = Double(max(hrZoneMin, hrZoneMax))
                if bpm < lo {
                    hrZoneStatus = "Sous la zone (\(Int(bpm.rounded())) < \(Int(lo)) bpm)"
                    if now.timeIntervalSince(lastHRAdjust) >= 30, beltSpeed < Proto.maxSpeed {
                        lastHRAdjust = now
                        setSpeed(min(Proto.maxSpeed, beltSpeed + 0.1))
                    }
                } else if bpm > hi {
                    hrZoneStatus = "Au-dessus (\(Int(bpm.rounded())) > \(Int(hi)) bpm)"
                    if now.timeIntervalSince(lastHRAdjust) >= 30, beltSpeed > Proto.minSpeed {
                        lastHRAdjust = now
                        setSpeed(max(Proto.minSpeed, beltSpeed - 0.1))
                    }
                } else {
                    hrZoneStatus = "Dans la zone (\(Int(lo))–\(Int(hi)) bpm)"
                }
            } else {
                hrZoneStatus = "En attente du pouls…"
            }
        } else {
            hrZoneStatus = nil
        }

        let progress: Double
        switch goal {
        case .none: progress = 0
        case .minutes(let m): progress = recorder.duration / (Double(m) * 60)
        case .km(let k): progress = recorder.meters / (k * 1000)
        case .steps(let s): progress = recorder.steps / Double(s)
        }
        goalProgress = min(progress, 1)
        if goal != .none, progress >= 1, !goalReached {
            goalReached = true
            switch goalAction {
            case .notifyOnly:
                Notifier.post("Objectif atteint", goal.label)
            case .cooldown:
                setSpeed(min(beltSpeed > 0 ? beltSpeed : 1.4, 1.4))
                Notifier.post("Objectif atteint", "\(goal.label) — retour au calme")
            case .pause:
                pause()
                Notifier.post("Objectif atteint", "\(goal.label) — tapis en pause")
            }
        }
    }
}

/// Notifications locales : visibles ecran eteint, et en banniere au premier
/// plan grace au delegue. Accompagnees d'un retour haptique.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    static func requestAuthorization() {
        let c = UNUserNotificationCenter.current()
        c.delegate = shared
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

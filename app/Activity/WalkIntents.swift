import AppIntents

/// Pont entre les intents et le tapis.
///
/// Les `LiveActivityIntent` s'executent dans le **processus de l'app**, meme
/// declenches depuis la Live Activity : l'app branche ces fermetures au
/// lancement (`AppModel`). Dans l'extension widget, qui ne fait que dessiner
/// les boutons, elles restent nil et ne sont jamais appelees.
@MainActor
enum WalkControl {
    static var nudge: ((Double) -> Void)?
    static var togglePause: (() -> Void)?
}

struct SpeedUpIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Accélérer le tapis"
    static var description = IntentDescription("Augmente la vitesse de 0,1 mph.")

    @MainActor
    func perform() async throws -> some IntentResult {
        WalkControl.nudge?(+0.1)
        return .result()
    }
}

struct SlowDownIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Ralentir le tapis"
    static var description = IntentDescription("Diminue la vitesse de 0,1 mph.")

    @MainActor
    func perform() async throws -> some IntentResult {
        WalkControl.nudge?(-0.1)
        return .result()
    }
}

struct TogglePauseIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Pause ou reprise du tapis"
    static var description = IntentDescription(
        "Met le tapis en pause, ou le relance à la dernière vitesse.")

    @MainActor
    func perform() async throws -> some IntentResult {
        WalkControl.togglePause?()
        return .result()
    }
}

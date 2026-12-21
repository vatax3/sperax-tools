import AppIntents

/// Phrases Siri, et actions du bouton Action / de l'app Raccourcis.
/// Ce sont les memes intents que les boutons de la Live Activity.
struct WalkShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SpeedUpIntent(),
                    phrases: ["Accélère avec \(.applicationName)",
                              "Accélérer le tapis avec \(.applicationName)"],
                    shortTitle: "Accélérer", systemImageName: "plus.circle")
        AppShortcut(intent: SlowDownIntent(),
                    phrases: ["Ralentis avec \(.applicationName)",
                              "Ralentir le tapis avec \(.applicationName)"],
                    shortTitle: "Ralentir", systemImageName: "minus.circle")
        AppShortcut(intent: TogglePauseIntent(),
                    phrases: ["Pause avec \(.applicationName)",
                              "Reprends avec \(.applicationName)"],
                    shortTitle: "Pause / reprise", systemImageName: "playpause")
    }
}

/// Reglage direct d'une vitesse, pour l'app Raccourcis (Siri ne sait pas
/// prendre un nombre decimal dans une phrase d'App Shortcut).
struct SetSpeedIntent: AppIntent {
    static var title: LocalizedStringResource = "Régler la vitesse du tapis"

    @Parameter(title: "Vitesse (mph)", inclusiveRange: (0.2, 3.8))
    var mph: Double

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.treadmill.setSpeed(mph)
        return .result()
    }
}

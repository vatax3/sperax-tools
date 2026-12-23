import Foundation

/// Un raccourci de vitesse (1 tap dans l'ecran principal).
struct SpeedPreset: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var mph: Double

    static let defaults: [SpeedPreset] = [
        SpeedPreset(name: "Call", mph: 1.2),
        SpeedPreset(name: "Bureau", mph: 1.6),
        SpeedPreset(name: "Marche", mph: 2.4),
        SpeedPreset(name: "Rapide", mph: 3.2),
    ]
}

/// Persiste les presets de vitesse et le suivi d'entretien (lubrification).
@MainActor
final class PreferencesStore: ObservableObject {
    @Published var presets: [SpeedPreset] {
        didSet { savePresets() }
    }

    /// Demarre automatiquement une seance des qu'une vitesse est demandee dans
    /// l'app ou detectee en telemetrie (telecommande / boutons du tapis).
    @Published var autoStart: Bool {
        didSet { UserDefaults.standard.set(autoStart, forKey: Keys.autoStart) }
    }

    /// Cloture et enregistre automatiquement la seance apres X minutes a vitesse 0.
    /// 0 = desactive (cloture manuelle uniquement).
    @Published var autoStopMinutes: Int {
        didSet { UserDefaults.standard.set(autoStopMinutes, forKey: Keys.autoStopMinutes) }
    }

    /// Synchronise l'unite physique du tapis (0x0013) avec le reglage km/h.
    @Published var syncTreadmillUnit: Bool {
        didSet { UserDefaults.standard.set(syncTreadmillUnit, forKey: Keys.syncUnit) }
    }

    /// Garde l'ecran de l'iPhone allume pendant la seance (desactive par defaut
    /// pour economiser la batterie : le BLE et la Live Activity tournent ecran eteint).
    @Published var keepScreenAwake: Bool {
        didSet { UserDefaults.standard.set(keepScreenAwake, forKey: Keys.keepAwake) }
    }

    /// Objectif quotidien de pas (0 = masque la barre de progression).
    @Published var dailyStepGoal: Int {
        didSet { UserDefaults.standard.set(dailyStepGoal, forKey: Keys.dailyStepGoal) }
    }

    /// Distance cumulee depuis la derniere lubrification de la bande, en metres.
    @Published var metersSinceLubrication: Double {
        didSet { UserDefaults.standard.set(metersSinceLubrication, forKey: Keys.lubMeters) }
    }

    /// Seuil de rappel de lubrification, en kilometres (defaut 150 km).
    @Published var lubricationThresholdKm: Double {
        didSet { UserDefaults.standard.set(lubricationThresholdKm, forKey: Keys.lubThreshold) }
    }

    var kmSinceLubrication: Double { metersSinceLubrication / 1000 }
    var needsLubrication: Bool {
        lubricationThresholdKm > 0 && kmSinceLubrication >= lubricationThresholdKm
    }

    private enum Keys {
        static let presets = "reglages.presets"
        static let autoStart = "reglages.demarrageAuto"
        static let autoStopMinutes = "reglages.arretAutoMinutes"
        static let syncUnit = "reglages.syncUniteTapis"
        static let keepAwake = "reglages.ecranAllume"
        static let dailyStepGoal = "reglages.objectifPasJour"
        static let lubMeters = "entretien.metresDepuisLubrification"
        static let lubThreshold = "entretien.seuilLubrificationKm"
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Keys.presets),
           let saved = try? JSONDecoder().decode([SpeedPreset].self, from: data),
           !saved.isEmpty {
            presets = saved
        } else {
            presets = SpeedPreset.defaults
        }
        autoStart = UserDefaults.standard.object(forKey: Keys.autoStart) as? Bool ?? true
        autoStopMinutes = UserDefaults.standard.object(forKey: Keys.autoStopMinutes) as? Int ?? 0
        syncTreadmillUnit = UserDefaults.standard.object(forKey: Keys.syncUnit) as? Bool ?? false
        keepScreenAwake = UserDefaults.standard.object(forKey: Keys.keepAwake) as? Bool ?? false
        dailyStepGoal = UserDefaults.standard.object(forKey: Keys.dailyStepGoal) as? Int ?? 10_000
        metersSinceLubrication = UserDefaults.standard.double(forKey: Keys.lubMeters)
        lubricationThresholdKm = UserDefaults.standard.object(forKey: Keys.lubThreshold) as? Double ?? 150
    }

    func recordDistance(_ meters: Double) {
        guard meters > 0 else { return }
        metersSinceLubrication += meters
    }

    func markLubricated() {
        metersSinceLubrication = 0
    }

    func resetPresets() {
        presets = SpeedPreset.defaults
    }

    private func savePresets() {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        UserDefaults.standard.set(data, forKey: Keys.presets)
    }
}

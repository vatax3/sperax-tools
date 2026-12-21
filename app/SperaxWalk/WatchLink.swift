import Foundation
import HealthKit

/// Liaison avec l'app Apple Watch, pour la frequence cardiaque.
///
/// Au demarrage d'une seance, l'iPhone lance l'app de la montre
/// (`startWatchApp`), qui ouvre une `HKWorkoutSession` et la **mirore** vers
/// l'iPhone (iOS 17 / watchOS 10). Les deux echangent ensuite des messages par
/// cette session : la montre envoie le pouls, l'iPhone la vitesse.
///
/// La montre abandonne sa propre seance a la fin : c'est l'iPhone qui ecrit la
/// seance dans Sante, pouls compris, pour ne pas la compter deux fois.
@MainActor
final class WatchLink: NSObject, ObservableObject {
    @Published private(set) var heartRate: Double?
    @Published private(set) var isConnected = false

    var onHeartRate: ((Double) -> Void)?
    var onNudge: ((Double) -> Void)?
    var onTogglePause: (() -> Void)?

    private let store: HKHealthStore
    private var session: HKWorkoutSession?
    private var lastSentSpeed: Double?

    init(store: HKHealthStore) {
        self.store = store
        super.init()
        // A poser des le lancement : la montre peut demarrer la session alors
        // que l'app iPhone est encore en arriere-plan.
        store.workoutSessionMirroringStartHandler = { [weak self] s in
            Task { @MainActor in self?.attach(s) }
        }
    }

    /// Lance l'app de la montre ; sans montre appairee, l'appel echoue en
    /// silence et la seance continue sans pouls.
    func startOnWatch() {
        let config = HKWorkoutConfiguration()
        config.activityType = .walking
        config.locationType = .indoor
        store.startWatchApp(with: config) { _, _ in }
    }

    func stopOnWatch() {
        send(WatchMessage(stop: true))
        session?.end()
    }

    func sendSpeed(_ mph: Double) {
        guard isConnected, mph != lastSentSpeed else { return }
        lastSentSpeed = mph
        send(WatchMessage(mph: mph, kmh: Units.useKmh, paused: mph == 0))
    }

    private func attach(_ s: HKWorkoutSession) {
        session = s
        s.delegate = self
        isConnected = true
        lastSentSpeed = nil
    }

    private func detach() {
        session = nil
        isConnected = false
        heartRate = nil
    }

    private func send(_ m: WatchMessage) {
        guard let s = session, let data = try? JSONEncoder().encode(m) else { return }
        Task { try? await s.sendToRemoteWorkoutSession(data: data) }
    }
}

extension WatchLink: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ s: HKWorkoutSession, didChangeTo to: HKWorkoutSessionState,
                                    from: HKWorkoutSessionState, date: Date) {
        guard to == .ended || to == .stopped else { return }
        Task { @MainActor in self.detach() }
    }

    nonisolated func workoutSession(_ s: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in self.detach() }
    }

    nonisolated func workoutSession(_ s: HKWorkoutSession,
                                    didDisconnectFromRemoteDeviceWithError error: Error?) {
        Task { @MainActor in self.detach() }
    }

    nonisolated func workoutSession(_ s: HKWorkoutSession,
                                    didReceiveDataFromRemoteWorkoutSession data: [Data]) {
        let messages = data.compactMap { try? JSONDecoder().decode(WatchMessage.self, from: $0) }
        Task { @MainActor in
            for m in messages {
                if let bpm = m.bpm {
                    self.heartRate = bpm
                    self.onHeartRate?(bpm)
                }
                if let delta = m.nudgeDelta {
                    self.onNudge?(delta)
                }
                if m.togglePause == true {
                    self.onTogglePause?()
                }
            }
        }
    }
}

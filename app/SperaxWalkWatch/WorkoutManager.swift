import Foundation
import HealthKit

/// Session d'entrainement de la montre, mirroree vers l'iPhone.
///
/// La seance de la montre est **abandonnee** a la fin (`discardWorkout`) :
/// l'iPhone ecrit deja la seance, pouls compris. La garder la ferait apparaitre
/// en double dans Sante.
@MainActor
final class WorkoutManager: NSObject, ObservableObject {
    static let shared = WorkoutManager()

    @Published private(set) var isRunning = false
    @Published private(set) var heartRate: Double?
    @Published private(set) var speedText: String?
    @Published private(set) var isPaused = false
    @Published private(set) var lastError: String?

    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?

    func requestAuthorization() async {
        do {
            try await store.requestAuthorization(toShare: [HKObjectType.workoutType()],
                                                 read: [HKQuantityType(.heartRate)])
        } catch {
            lastError = error.localizedDescription
        }
    }

    func start(_ config: HKWorkoutConfiguration) {
        guard session == nil else { return }
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
            s.delegate = self
            b.delegate = self
            session = s
            builder = b
            let start = Date()
            s.startActivity(with: start)
            isRunning = true
            lastError = nil
            Task {
                do {
                    try await b.beginCollection(at: start)
                    try await s.startMirroringToCompanionDevice()
                } catch {
                    lastError = error.localizedDescription
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() {
        session?.end()
    }

    func nudge(_ delta: Double) {
        send(WatchMessage(nudgeDelta: delta))
    }

    func togglePause() {
        send(WatchMessage(togglePause: true))
    }

    private func finished(at date: Date) {
        guard let b = builder else { return }
        builder = nil
        session = nil
        isRunning = false
        heartRate = nil
        speedText = nil
        Task {
            try? await b.endCollection(at: date)
            b.discardWorkout()
        }
    }

    private func send(_ m: WatchMessage) {
        guard let s = session, let data = try? JSONEncoder().encode(m) else { return }
        Task { try? await s.sendToRemoteWorkoutSession(data: data) }
    }

    fileprivate func received(_ m: WatchMessage) {
        if m.stop == true { stop() }
        if let paused = m.paused { isPaused = paused }
        if let mph = m.mph {
            let kmh = m.kmh ?? false
            speedText = String(format: kmh ? "%.1f km/h" : "%.1f mph", kmh ? mph * 1.609344 : mph)
        }
    }

    fileprivate func heartRateUpdated(_ bpm: Double) {
        heartRate = bpm
        send(WatchMessage(bpm: bpm))
    }
}

extension WorkoutManager: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ s: HKWorkoutSession, didChangeTo to: HKWorkoutSessionState,
                                    from: HKWorkoutSessionState, date: Date) {
        guard to == .ended else { return }
        Task { @MainActor in self.finished(at: date) }
    }

    nonisolated func workoutSession(_ s: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in
            self.lastError = error.localizedDescription
            self.finished(at: Date())
        }
    }

    nonisolated func workoutSession(_ s: HKWorkoutSession,
                                    didReceiveDataFromRemoteWorkoutSession data: [Data]) {
        let messages = data.compactMap { try? JSONDecoder().decode(WatchMessage.self, from: $0) }
        Task { @MainActor in messages.forEach(self.received) }
    }
}

extension WorkoutManager: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilderDidCollectEvent(_ b: HKLiveWorkoutBuilder) {}

    nonisolated func workoutBuilder(_ b: HKLiveWorkoutBuilder,
                                    didCollectDataOf types: Set<HKSampleType>) {
        let hr = HKQuantityType(.heartRate)
        guard types.contains(hr),
              let q = b.statistics(for: hr)?.mostRecentQuantity() else { return }
        let bpm = q.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
        Task { @MainActor in self.heartRateUpdated(bpm) }
    }
}

import HealthKit
import SwiftUI
import WatchKit

/// App Apple Watch : mesure le pouls pendant la seance et l'envoie a l'iPhone.
///
/// Elle est lancee par l'iPhone au demarrage d'une seance
/// (`HKHealthStore.startWatchApp`), qui lui transmet la configuration
/// d'entrainement via `handle(_:)`. Elle peut aussi etre ouverte a la main.
@main
struct SperaxWalkWatchApp: App {
    @WKApplicationDelegateAdaptor private var delegate: WatchDelegate

    var body: some Scene {
        WindowGroup { WatchView(workout: .shared) }
    }
}

final class WatchDelegate: NSObject, WKApplicationDelegate {
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        Task { @MainActor in WorkoutManager.shared.start(workoutConfiguration) }
    }
}

struct WatchView: View {
    @ObservedObject var workout: WorkoutManager

    var body: some View {
        VStack(spacing: 8) {
            if workout.isRunning {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "heart.fill").foregroundStyle(.red)
                    Text(workout.heartRate.map { String(format: "%.0f", $0) } ?? "--")
                        .font(.system(size: 44, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text("bpm").font(.caption2).foregroundStyle(.secondary)
                }
                if let v = workout.speedText {
                    Text(v).font(.title3).monospacedDigit().foregroundStyle(.green)
                }
                HStack(spacing: 8) {
                    Button { workout.nudge(-0.1) } label: {
                        Image(systemName: "minus")
                    }
                    Button { workout.togglePause() } label: {
                        Image(systemName: workout.isPaused ? "play.fill" : "pause.fill")
                    }
                    Button { workout.nudge(+0.1) } label: {
                        Image(systemName: "plus")
                    }
                }
                .buttonStyle(.bordered)
                Button("Terminer", role: .destructive) { workout.stop() }
            } else {
                Image(systemName: "figure.walk").font(.largeTitle).foregroundStyle(.green)
                Text("Démarrez la séance sur l'iPhone, ou ici.")
                    .font(.footnote).multilineTextAlignment(.center)
                Button("Démarrer") {
                    let c = HKWorkoutConfiguration()
                    c.activityType = .walking
                    c.locationType = .indoor
                    workout.start(c)
                }
            }
            if let e = workout.lastError {
                Text(e).font(.caption2).foregroundStyle(.orange)
            }
        }
        .task { await workout.requestAuthorization() }
    }
}

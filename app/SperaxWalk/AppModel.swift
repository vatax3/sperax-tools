import Foundation

/// Les modeles de l'app, crees une seule fois au lancement.
///
/// Ils vivent ici et non dans `ContentView` pour deux raisons : iOS peut
/// relancer l'app en arriere-plan (restauration BLE, intent Siri ou Live
/// Activity) sans jamais creer de vue, et les intents doivent atteindre le tapis.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let treadmill = TreadmillController()
    let recorder = WorkoutRecorder()
    let health = HealthStore()
    let activity = WalkActivityController()

    private init() {
        // Ces rappels partent des evenements BLE : ils tournent aussi en
        // arriere-plan, contrairement a la vue.
        treadmill.onSpeedChange = { [unowned self] mph in
            recorder.speedChanged(to: mph)
            refreshActivity()
        }
        treadmill.onTelemetry = { [unowned self] t in
            recorder.stepsReported(t.steps)
            recorder.tick()
            refreshActivity()
        }
        treadmill.onStateChange = { [unowned self] in refreshActivity() }

        WalkControl.nudge = { [unowned self] d in treadmill.nudge(d) }
        WalkControl.togglePause = { [unowned self] in treadmill.togglePause() }

        recorder.restoreIfNeeded()   // seance interrompue par une terminaison
        if recorder.isRunning, let s = recorder.startDate {
            activity.start(at: s, state: activityState)
        } else if activity.isActive {
            activity.end(nil)        // activite orpheline d'une execution precedente
        }
    }

    var activityState: WalkAttributes.ContentState {
        .init(mph: treadmill.beltSpeed,
              meters: recorder.meters,
              steps: Int(recorder.steps.rounded()),
              paused: treadmill.speed == 0,
              connected: treadmill.isReady)
    }

    private func refreshActivity() {
        guard recorder.isRunning else { return }
        activity.update(activityState)
    }

    func startSession() {
        recorder.start(currentSpeed: treadmill.beltSpeed)
        if let s = recorder.startDate { activity.start(at: s, state: activityState) }
    }

    /// Arrete le tapis et clot la seance ; rend les paliers a ecrire dans Sante.
    func finishSession() -> (start: Date, end: Date, segments: [Segment])? {
        treadmill.stop()
        let result = recorder.finish()
        var final = activityState
        final.mph = 0
        final.paused = true
        activity.end(final)
        return result
    }
}

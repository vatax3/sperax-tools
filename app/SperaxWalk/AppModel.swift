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
    let health: HealthStore
    let activity = WalkActivityController()
    let history = SessionHistory()
    let coach = Coach()
    let watch: WatchLink

    private init() {
        let h = HealthStore()
        health = h
        watch = WatchLink(store: h.store)
        // Ces rappels partent des evenements BLE : ils tournent aussi en
        // arriere-plan, contrairement a la vue.
        treadmill.onSpeedChange = { [unowned self] mph in
            recorder.speedChanged(to: mph)
            watch.sendSpeed(mph)
            refreshActivity()
        }
        treadmill.onTelemetry = { [unowned self] t in
            recorder.stepsReported(t.steps)
            recorder.distanceReported(t.distanceRaw)
            recorder.tick()
            coach.tick(recorder: recorder, beltSpeed: treadmill.beltSpeed,
                       setSpeed: { [unowned self] in treadmill.setSpeed($0) },
                       pause: { [unowned self] in treadmill.pause() })
            refreshActivity()
        }
        watch.onHeartRate = { [unowned self] bpm in
            recorder.heartRateReported(bpm)
            refreshActivity()
        }
        treadmill.onStateChange = { [unowned self] in refreshActivity() }

        WalkControl.nudge = { [unowned self] d in treadmill.nudge(d) }
        WalkControl.togglePause = { [unowned self] in treadmill.togglePause() }

        Notifier.requestAuthorization()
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
              connected: treadmill.isReady,
              kmh: Units.useKmh,
              bpm: watch.heartRate.map { Int($0.rounded()) },
              stage: coach.currentStage.map { _ in
                  "\((coach.stageIndex ?? 0) + 1)/\(coach.program?.stages.count ?? 0)" })
    }

    private func refreshActivity() {
        guard recorder.isRunning else { return }
        activity.update(activityState)
    }

    func startSession() {
        recorder.start(currentSpeed: treadmill.beltSpeed)
        coach.sessionStarted()
        watch.startOnWatch()
        if let s = recorder.startDate { activity.start(at: s, state: activityState) }
    }

    /// Arrete le tapis et clot la seance ; rend les paliers a ecrire dans Sante.
    func finishSession() -> FinishedSession? {
        treadmill.stop()
        let kcal = recorder.kcal, meters = recorder.meters
        let steps = Int(recorder.steps.rounded()), fromDevice = recorder.stepsAreFromDevice
        let result = recorder.finish()
        coach.sessionEnded()
        watch.stopOnWatch()
        if let r = result, r.end.timeIntervalSince(r.start) >= 60 {
            history.add(PastSession(
                start: r.start, end: r.end, segments: r.allSegments, meters: meters,
                steps: steps, stepsFromDevice: fromDevice, kcal: kcal,
                heartRateAverage: r.heartRates.isEmpty ? nil
                    : r.heartRates.reduce(0) { $0 + $1.bpm } / Double(r.heartRates.count),
                heartRateMax: r.heartRates.map(\.bpm).max(),
                programName: coach.program?.name))
        }
        var final = activityState
        final.mph = 0
        final.paused = true
        activity.end(final)
        return result
    }
}

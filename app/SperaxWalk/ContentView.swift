import SwiftUI

struct ContentView: View {
    // Crees au lancement par AppModel, pas par la vue : iOS peut relancer
    // l'app en arriere-plan sans jamais l'afficher.
    @ObservedObject private var treadmill = AppModel.shared.treadmill
    @ObservedObject private var recorder = AppModel.shared.recorder
    @ObservedObject private var health = AppModel.shared.health

    @State private var showingSettings = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    connectionBanner
                    speedDial
                    speedControls
                    sessionStats
                    sessionButton
                    if let msg = health.lastSaveMessage {
                        Text(msg).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    authorizationNotice
                }
                .padding()
            }
            .navigationTitle("Tapis")
            .toolbar {
                Button { showingSettings = true } label: { Image(systemName: "gearshape") }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView(recorder: recorder, health: health, treadmill: treadmill)
            }
        }
        .task {
            await health.requestAuthorization()
            let (h, m) = await health.loadBodyMetrics()
            // La longueur de pas retenue (souvent mesuree) prime sur l'estimation
            // depuis la taille ; la masse de Sante, plus recente, prime toujours.
            if let h, !recorder.hasSavedStepLength { recorder.stepLength = 0.415 * h }
            if let m { recorder.bodyMass = m }
        }
        .onChange(of: recorder.isRunning) { _, running in
            UIApplication.shared.isIdleTimerDisabled = running
        }
    }

    // MARK: Sous-vues

    private var connectionBanner: some View {
        HStack {
            Circle()
                .fill(treadmill.isReady ? .green : .orange)
                .frame(width: 10, height: 10)
            Text(treadmill.state.label).font(.subheadline)
            Spacer()
            if case .disconnected = treadmill.state {
                Button("Réessayer") { treadmill.reconnect() }.font(.subheadline)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var speedDial: some View {
        VStack(spacing: 2) {
            Text(String(format: "%.1f", treadmill.speed))
                .font(.system(size: 76, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text("mph").font(.headline).foregroundStyle(.secondary)
        }
    }

    private var speedControls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                stepButton("minus", by: -0.1)
                Slider(
                    value: Binding(get: { treadmill.speed },
                                   set: { treadmill.setSpeed($0) }),
                    in: Proto.minSpeed...Proto.maxSpeed, step: 0.1)
                stepButton("plus", by: +0.1)
            }
            HStack {
                Text(String(format: "%.1f", Proto.minSpeed))
                Spacer()
                Text(String(format: "%.1f mph max", Proto.maxSpeed))
            }
            .font(.caption2).foregroundStyle(.secondary)

            Button(role: .destructive) { treadmill.stop() } label: {
                Label("Arrêt", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!treadmill.isReady || treadmill.speed == 0)
        }
        .disabled(!treadmill.isReady)
    }

    private func stepButton(_ icon: String, by delta: Double) -> some View {
        Button {
            treadmill.nudge(delta)
        } label: {
            Image(systemName: icon).font(.title2).frame(width: 44, height: 44)
        }
        .buttonStyle(.bordered)
    }

    private var sessionStats: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                stat("Durée", format(recorder.duration))
                stat("Distance", String(format: "%.2f km", recorder.meters / 1000))
            }
            GridRow {
                stat(recorder.stepsAreFromDevice ? "Pas (tapis)" : "Pas (estimés)",
                     String(Int(recorder.steps.rounded())))
                stat("Calories", String(format: "%.0f kcal", recorder.kcal))
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private var sessionButton: some View {
        Button {
            if recorder.isRunning {
                if let s = AppModel.shared.finishSession() {
                    saving = true
                    Task {
                        await health.save(start: s.start, end: s.end, segments: s.segments,
                                          stepLength: recorder.stepLength,
                                          bodyMass: recorder.bodyMass,
                                          deviceSteps: recorder.deviceSteps)
                        saving = false
                    }
                }
            } else {
                AppModel.shared.startSession()
            }
        } label: {
            Label(recorder.isRunning ? "Terminer et enregistrer" : "Démarrer la séance",
                  systemImage: recorder.isRunning ? "checkmark.circle.fill" : "figure.walk")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(saving)
    }

    @ViewBuilder
    private var authorizationNotice: some View {
        switch health.status {
        case .denied(let what):
            Label("Santé refusée pour : \(what). Les totaux du jour resteront incomplets.",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(.orange)
        case .unavailable:
            Label("Santé indisponible sur cet appareil.", systemImage: "xmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private func format(_ t: TimeInterval) -> String {
        String(format: "%d:%02d:%02d", Int(t) / 3600, (Int(t) % 3600) / 60, Int(t) % 60)
    }
}

// MARK: - Reglages

struct SettingsView: View {
    @ObservedObject var recorder: WorkoutRecorder
    @ObservedObject var health: HealthStore
    @ObservedObject var treadmill: TreadmillController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Longueur de pas") {
                        Text(String(format: "%.2f m", recorder.stepLength)).monospacedDigit()
                    }
                    Slider(value: $recorder.stepLength, in: 0.4...1.0, step: 0.01)
                    if let m = recorder.measuredStepLength {
                        LabeledContent("Mesurée sur la séance") {
                            HStack(spacing: 10) {
                                Text(String(format: "%.2f m", m)).monospacedDigit()
                                Button("Utiliser") { recorder.stepLength = m }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                    LabeledContent("Masse") {
                        Text(String(format: "%.0f kg", recorder.bodyMass)).monospacedDigit()
                    }
                    Slider(value: $recorder.bodyMass, in: 35...150, step: 1)
                } header: {
                    Text("Calcul")
                } footer: {
                    Text("Les pas viennent du capteur du tapis. La longueur de pas sert au "
                         + "repli s'il n'en rapporte aucun, et à l'import de l'historique, où "
                         + "les pas ne peuvent qu'être déduits de la distance. « Mesurée sur "
                         + "la séance » est le rapport distance ÷ pas réellement comptés : "
                         + "c'est la valeur la plus juste pour vous. Les calories suivent "
                         + "l'équation ACSM de marche sans inclinaison. La masse est reprise de "
                         + "Santé à chaque lancement quand elle y figure.")
                }

                Section {
                    Toggle("Distance", isOn: $health.writeDistance)
                    Toggle("Pas", isOn: $health.writeSteps)
                    NavigationLink("Importer l'historique…") {
                        HistoryImportView(health: health, stepLength: recorder.stepLength)
                    }
                } header: {
                    Text("Écriture dans Santé")
                } footer: {
                    Text("Si vous gardez l'iPhone sur vous pendant la séance, son podomètre "
                         + "compte déjà des pas et une distance. Écrire ceux du tapis en plus "
                         + "peut donc les compter deux fois. Désactivez ici si c'est le cas.")
                }

                Section("Diagnostic") {
                    LabeledContent("État", value: treadmill.state.label)
                    LabeledContent("Dernière trame") {
                        Text(treadmill.lastFrame.isEmpty ? "—" : treadmill.lastFrame)
                            .font(.caption.monospaced())
                    }
                    if let t = treadmill.telemetry {
                        LabeledContent("État tapis", value: t.state.map(String.init(describing:)) ?? "?")
                        LabeledContent("Vitesse tapis", value: String(format: "%.1f", t.mph))
                        LabeledContent("Pas", value: String(t.steps))
                        LabeledContent("Temps", value: "\(t.seconds) s")
                        LabeledContent("Distance brute", value: String(t.distanceRaw))
                        LabeledContent("Calories", value: String(format: "%.1f", t.kcal))
                        LabeledContent("Verrou / main courante",
                                       value: "\(t.safetyLock) / \(t.handrail)")
                    }
                }
            }
            .navigationTitle("Réglages")
            .toolbar { Button("OK") { dismiss() } }
        }
    }
}

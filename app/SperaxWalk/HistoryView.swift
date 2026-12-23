import Charts
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @ObservedObject var history: SessionHistory
    @ObservedObject var prefs: PreferencesStore
    @ObservedObject var health: HealthStore
    @AppStorage(Units.kmhKey) private var kmh = false

    var body: some View {
        List {
            if !history.sessions.isEmpty {
                Section("Résumé") {
                    let w = history.weekStats
                    let m = history.monthStats
                    LabeledContent("Série en cours",
                                   value: "\(history.currentStreakDays) jour\(history.currentStreakDays > 1 ? "s" : "")")
                    LabeledContent("7 derniers jours") {
                        Text(String(format: "%.1f km · %d pas · %@",
                                    w.totalMeters / 1000, w.totalSteps, Units.duration(w.totalDuration)))
                            .font(.subheadline).monospacedDigit()
                    }
                    LabeledContent("30 derniers jours") {
                        Text(String(format: "%.1f km · %d pas · %@",
                                    m.totalMeters / 1000, m.totalSteps, Units.duration(m.totalDuration)))
                            .font(.subheadline).monospacedDigit()
                    }
                }
            }

            if prefs.needsLubrication {
                Section {
                    Label(String(format: "Lubrification conseillée (%.0f / %.0f km depuis le dernier entretien)",
                                 prefs.kmSinceLubrication, prefs.lubricationThresholdKm),
                          systemImage: "drop.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.subheadline)
                }
            }

            Section("Séances") {
                if history.sessions.isEmpty {
                    Text("Aucune séance enregistrée pour l'instant.")
                        .foregroundStyle(.secondary)
                }
                ForEach(history.sessions) { s in
                    NavigationLink {
                        SessionDetailView(sessionID: s.id, fallback: s,
                                          history: history, health: health, kmh: kmh)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.start.formatted(date: .abbreviated, time: .shortened))
                                .font(.headline)
                            Text("\(Units.duration(s.duration)) · "
                                 + String(format: "%.2f km", s.meters / 1000)
                                 + " · \(s.steps) pas")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                .onDelete { history.delete(at: $0) }
            }
        }
        .navigationTitle("Historique")
    }
}

/// Export paresseux : le fichier CSV ou TCX n'est genere qu'au clic sur
/// ShareLink, jamais pendant le rendu SwiftUI de la vue detail.
private struct SessionExportFile: Transferable {
    let filename: String
    let contentType: UTType
    let build: @Sendable () -> Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(item.filename)
            try item.build().write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

private struct SessionDetailView: View {
    let sessionID: UUID
    let fallback: PastSession
    @ObservedObject var history: SessionHistory
    @ObservedObject var health: HealthStore
    let kmh: Bool

    @State private var importingHR = false
    @State private var hrImportMessage: String?

    private var session: PastSession {
        history.sessions.first { $0.id == sessionID } ?? fallback
    }

    /// Points d'une courbe en escalier : debut et fin de chaque palier.
    private var points: [(Date, Double)] {
        session.segments.flatMap { seg -> [(Date, Double)] in
            let v = kmh ? seg.mph * Units.kmPerMile : seg.mph
            return [(seg.start, v), (seg.end, v)]
        }
    }

    private var fileStem: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return "SperaxWalk_\(f.string(from: session.start))"
    }

    private var csvFile: SessionExportFile {
        let s = session
        return SessionExportFile(filename: "\(fileStem).csv", contentType: .commaSeparatedText) {
            Data(s.exportCSV().utf8)
        }
    }

    private var tcxFile: SessionExportFile {
        let s = session
        return SessionExportFile(filename: "\(fileStem).tcx", contentType: .xml) {
            Data(s.exportTCX().utf8)
        }
    }

    var body: some View {
        List {
            Section {
                Chart(Array(points.enumerated()), id: \.offset) { _, p in
                    LineMark(x: .value("Heure", p.0), y: .value("Vitesse", p.1))
                        .interpolationMethod(.linear)
                    AreaMark(x: .value("Heure", p.0), y: .value("Vitesse", p.1))
                        .foregroundStyle(.green.opacity(0.15))
                }
                .foregroundStyle(.green)
                .chartYAxisLabel(Units.speedUnit(kmh: kmh))
                .frame(height: 190)
            } header: {
                Text("Vitesse")
            }

            if let hrs = session.heartRateSamples, hrs.count >= 2 {
                Section("Fréquence cardiaque") {
                    Chart(Array(hrs.enumerated()), id: \.offset) { _, sample in
                        LineMark(x: .value("Heure", sample.date), y: .value("BPM", sample.bpm))
                            .interpolationMethod(.catmullRom)
                        AreaMark(x: .value("Heure", sample.date), y: .value("BPM", sample.bpm))
                            .foregroundStyle(.red.opacity(0.14))
                    }
                    .foregroundStyle(.red)
                    .chartYAxisLabel("bpm")
                    .frame(height: 170)
                }
            }

            Section {
                LabeledContent("Durée", value: Units.duration(session.duration))
                LabeledContent("Distance", value: String(format: "%.2f km", session.meters / 1000))
                LabeledContent(session.stepsFromDevice ? "Pas (tapis)" : "Pas (estimés)",
                               value: "\(session.steps)")
                LabeledContent("Calories", value: String(format: "%.0f kcal", session.kcal))
                if session.duration > 0 {
                    LabeledContent("Vitesse moyenne",
                                   value: Units.speed(session.meters / 1609.344
                                                      / (session.duration / 3600), kmh: kmh))
                }
                if let a = session.heartRateAverage, let m = session.heartRateMax {
                    LabeledContent("Fréquence cardiaque",
                                   value: String(format: "%.0f moy. · %.0f max bpm", a, m))
                }
                if let p = session.programName {
                    LabeledContent("Programme", value: p)
                }
            }

            Section {
                Button {
                    importingHR = true
                    hrImportMessage = nil
                    Task {
                        let samples = await health.fetchHeartRates(from: session.start,
                                                                   to: session.end)
                        if samples.isEmpty {
                            hrImportMessage = "Aucune mesure cardio trouvée dans Apple Santé sur ce créneau."
                        } else {
                            history.updateHeartRate(id: session.id, samples: samples)
                            hrImportMessage = "\(samples.count) mesure\(samples.count > 1 ? "s" : "") importée\(samples.count > 1 ? "s" : "") depuis Santé."
                        }
                        importingHR = false
                    }
                } label: {
                    HStack {
                        Label(session.heartRateAverage == nil
                              ? "Importer le pouls depuis Apple Santé"
                              : "Actualiser le pouls depuis Apple Santé",
                              systemImage: "heart.text.square")
                        if importingHR { Spacer(); ProgressView() }
                    }
                }
                .disabled(importingHR)

                if let msg = hrImportMessage {
                    Text(msg).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Récupère le pouls synchronisé dans Santé (ex. Fitbit Air via Google Health ou Apple Watch) même sans partage BLE en direct.")
            }

            Section("Export") {
                ShareLink(item: csvFile, preview: SharePreview("\(fileStem).csv")) {
                    Label("Exporter en CSV", systemImage: "tablecells")
                }
                ShareLink(item: tcxFile, preview: SharePreview("\(fileStem).tcx")) {
                    Label("Exporter en TCX (Strava / Garmin)", systemImage: "square.and.arrow.up")
                }
            }
        }
        .navigationTitle(session.start.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
    }
}

import Charts
import SwiftUI

struct HistoryView: View {
    @ObservedObject var history: SessionHistory
    @ObservedObject var prefs: PreferencesStore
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
                        SessionDetailView(session: s, kmh: kmh)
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

private struct SessionDetailView: View {
    let session: PastSession
    let kmh: Bool

    /// Points d'une courbe en escalier : debut et fin de chaque palier.
    private var points: [(Date, Double)] {
        session.segments.flatMap { seg -> [(Date, Double)] in
            let v = kmh ? seg.mph * Units.kmPerMile : seg.mph
            return [(seg.start, v), (seg.end, v)]
        }
    }

    private func writeTempFile(name: String, content: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? content.data(using: .utf8)?.write(to: url, options: .atomic)
        return url
    }

    private var fileStem: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return "SperaxWalk_\(f.string(from: session.start))"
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
                .frame(height: 200)
            } header: {
                Text("Vitesse")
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

            Section("Export") {
                ShareLink(item: writeTempFile(name: "\(fileStem).csv",
                                              content: session.exportCSV())) {
                    Label("Exporter en CSV", systemImage: "tablecells")
                }
                ShareLink(item: writeTempFile(name: "\(fileStem).tcx",
                                              content: session.exportTCX())) {
                    Label("Exporter en TCX (Strava / Garmin)", systemImage: "square.and.arrow.up")
                }
            }
        }
        .navigationTitle(session.start.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
    }
}

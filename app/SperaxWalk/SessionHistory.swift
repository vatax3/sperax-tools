import Foundation

/// Une seance terminee, gardee dans l'app.
struct PastSession: Identifiable, Codable {
    var id = UUID()
    let start: Date
    let end: Date
    /// Tous les paliers, pauses comprises : courbe de vitesse.
    let segments: [Segment]
    let meters: Double
    let steps: Int
    let stepsFromDevice: Bool
    let kcal: Double
    var heartRateAverage: Double?
    var heartRateMax: Double?
    /// Echantillons cardio sous-echantillonnes (~15 s) pour courbe et TCX.
    var heartRateSamples: [HeartRateSample]? = nil
    let programName: String?

    var duration: TimeInterval { end.timeIntervalSince(start) }

    /// Export CSV des paliers de la seance.
    func exportCSV() -> String {
        let iso = ISO8601DateFormatter()
        var lines = ["debut,fin,duree_s,vitesse_mph,vitesse_kmh,distance_m"]
        for s in segments {
            let kmh = s.mph * Units.kmPerMile
            lines.append(String(
                format: "%@,%@,%.1f,%.2f,%.2f,%.1f",
                iso.string(from: s.start), iso.string(from: s.end),
                s.duration, s.mph, kmh, s.meters
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Export TCX (Garmin Training Center XML) importable dans Strava / Garmin.
    func exportTCX() -> String {
        let iso = ISO8601DateFormatter()
        let hrSamples = heartRateSamples ?? []
        func hrTag(near date: Date) -> String {
            guard let nearest = hrSamples.min(by: {
                abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
            }), abs(nearest.date.timeIntervalSince(date)) <= 30 else { return "" }
            return "\n                        <HeartRateBpm><Value>\(Int(nearest.bpm.rounded()))</Value></HeartRateBpm>"
        }
        var cumMeters: Double = 0
        var trackpoints = ""
        for s in segments where s.duration > 0 {
            let startTP = iso.string(from: s.start)
            let endTP = iso.string(from: s.end)
            let mps = s.mph * 1609.344 / 3600
            trackpoints += """
                      <Trackpoint>
                        <Time>\(startTP)</Time>
                        <DistanceMeters>\(String(format: "%.1f", cumMeters))</DistanceMeters>\(hrTag(near: s.start))
                        <Extensions><ns3:TPX><ns3:Speed>\(String(format: "%.3f", mps))</ns3:Speed></ns3:TPX></Extensions>
                      </Trackpoint>

            """
            cumMeters += s.meters
            trackpoints += """
                      <Trackpoint>
                        <Time>\(endTP)</Time>
                        <DistanceMeters>\(String(format: "%.1f", cumMeters))</DistanceMeters>\(hrTag(near: s.end))
                        <Extensions><ns3:TPX><ns3:Speed>\(String(format: "%.3f", mps))</ns3:Speed></ns3:TPX></Extensions>
                      </Trackpoint>

            """
        }
        let hrXML: String = {
            var s = ""
            if let avg = heartRateAverage {
                s += "        <AverageHeartRateBpm><Value>\(Int(avg.rounded()))</Value></AverageHeartRateBpm>\n"
            }
            if let max = heartRateMax {
                s += "        <MaximumHeartRateBpm><Value>\(Int(max.rounded()))</Value></MaximumHeartRateBpm>\n"
            }
            return s
        }()

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2"
                                xmlns:ns3="http://www.garmin.com/xmlschemas/ActivityExtension/v2">
          <Activities>
            <Activity Sport="Other">
              <Id>\(iso.string(from: start))</Id>
              <Lap StartTime="\(iso.string(from: start))">
                <TotalTimeSeconds>\(String(format: "%.1f", duration))</TotalTimeSeconds>
                <DistanceMeters>\(String(format: "%.1f", meters))</DistanceMeters>
                <Calories>\(Int(kcal.rounded()))</Calories>
        \(hrXML)        <Intensity>Active</Intensity>
                <TriggerMethod>Manual</TriggerMethod>
                <Track>
        \(trackpoints)        </Track>
              </Lap>
            </Activity>
          </Activities>
        </TrainingCenterDatabase>
        """
    }
}

/// Resume statistique sur une periode (semaine, mois, total).
struct PeriodStats {
    let sessionsCount: Int
    let totalDuration: TimeInterval
    let totalMeters: Double
    let totalSteps: Int
}

/// Historique des seances, dans un fichier JSON des Documents de l'app.
///
/// Sante garde deja les seances, mais pas les paliers : c'est ce qui permet de
/// revoir la courbe de vitesse.
@MainActor
final class SessionHistory: ObservableObject {
    @Published private(set) var sessions: [PastSession] = []

    private let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("historique.json")

    init() {
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([PastSession].self, from: data) {
            sessions = saved
        }
    }

    func add(_ s: PastSession) {
        sessions.insert(s, at: 0)
        save()
    }

    func delete(at offsets: IndexSet) {
        sessions.remove(atOffsets: offsets)
        save()
    }

    /// Met a jour la frequence cardiaque d'une seance passee (ex. apres
    /// rattrapage depuis Apple Sante / Fitbit Air via Google Health).
    func updateHeartRate(id: UUID, samples: [HeartRateSample]) {
        guard !samples.isEmpty,
              let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].heartRateAverage =
            samples.reduce(0) { $0 + $1.bpm } / Double(samples.count)
        sessions[idx].heartRateMax = samples.map(\.bpm).max()
        let thinned = Self.downsampleHeartRates(samples, interval: 15)
        sessions[idx].heartRateSamples = thinned.isEmpty ? nil : thinned
        save()
    }

    /// Garde un point cardio toutes les `interval` secondes pour la courbe
    /// d'historique et l'export TCX, sans alourdir `historique.json`.
    static func downsampleHeartRates(_ samples: [HeartRateSample],
                                     interval: TimeInterval) -> [HeartRateSample] {
        var out: [HeartRateSample] = []
        var lastDate: Date?
        for s in samples {
            if let d = lastDate, s.date.timeIntervalSince(d) < interval { continue }
            out.append(s)
            lastDate = s.date
        }
        return out
    }

    /// Statistiques sur les 7 derniers jours.
    var weekStats: PeriodStats { stats(sinceDaysAgo: 7) }
    /// Statistiques sur les 30 derniers jours.
    var monthStats: PeriodStats { stats(sinceDaysAgo: 30) }

    /// Nombre de jours consecutifs avec au moins une seance (aujourd'hui ou hier).
    var currentStreakDays: Int {
        let cal = Calendar.current
        let days = Set(sessions.map { cal.startOfDay(for: $0.start) })
        guard !days.isEmpty else { return 0 }
        var day = cal.startOfDay(for: Date())
        if !days.contains(day) {
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: day),
                  days.contains(yesterday) else { return 0 }
            day = yesterday
        }
        var streak = 0
        while days.contains(day) {
            streak += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: day) else { break }
            day = prev
        }
        return streak
    }

    private func stats(sinceDaysAgo days: Int) -> PeriodStats {
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? .distantPast
        let subset = sessions.filter { $0.start >= cutoff }
        return PeriodStats(
            sessionsCount: subset.count,
            totalDuration: subset.reduce(0) { $0 + $1.duration },
            totalMeters: subset.reduce(0) { $0 + $1.meters },
            totalSteps: subset.reduce(0) { $0 + $1.steps }
        )
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(sessions) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

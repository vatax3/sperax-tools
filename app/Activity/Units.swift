import Foundation

/// Affichage des vitesses. Le protocole du tapis reste en mph (dixiemes de
/// mph) : seul l'affichage change, les pas de +/- 0,1 restent en mph.
enum Units {
    static let kmhKey = "reglages.kmh"
    static let kmPerMile = 1.609344

    static var useKmh: Bool { UserDefaults.standard.bool(forKey: kmhKey) }

    static func speedValue(_ mph: Double, kmh: Bool) -> String {
        String(format: "%.1f", kmh ? mph * kmPerMile : mph)
    }

    static func speedUnit(kmh: Bool) -> String { kmh ? "km/h" : "mph" }

    static func speed(_ mph: Double, kmh: Bool) -> String {
        "\(speedValue(mph, kmh: kmh)) \(speedUnit(kmh: kmh))"
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

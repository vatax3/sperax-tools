import Foundation

/// Message echange entre l'iPhone et la montre par la session d'entrainement
/// miroir. Compile dans les deux apps.
struct WatchMessage: Codable {
    /// Montre -> iPhone : frequence cardiaque.
    var bpm: Double?
    /// iPhone -> montre : vitesse reelle du tapis, et unite d'affichage.
    var mph: Double?
    var kmh: Bool?
    /// iPhone -> montre : fin de seance.
    var stop: Bool?
}

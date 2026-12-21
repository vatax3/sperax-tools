import Foundation

/// Message echange entre l'iPhone et la montre par la session d'entrainement
/// miroir. Compile dans les deux apps.
struct WatchMessage: Codable {
    /// Montre -> iPhone : frequence cardiaque.
    var bpm: Double?
    /// Montre -> iPhone : commande de pilotage du tapis ("nudge" +/-0.1, "togglePause").
    var nudgeDelta: Double?
    var togglePause: Bool?
    /// iPhone -> montre : vitesse reelle du tapis, etat pause et unite d'affichage.
    var mph: Double?
    var kmh: Bool?
    var paused: Bool?
    /// iPhone -> montre : fin de seance.
    var stop: Bool?
}

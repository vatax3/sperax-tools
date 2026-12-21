// Protocole BLE du tapis SPERAX_RM01 — source unique, partagee par l'app iOS
// et les outils de reverse en ligne de commande.
//
// Trame :  F5  [LEN]  [CMD_HI CMD_LO]  [payload…]  [CRC lo,hi]  FA
//          \_________________________________________________/
//                          tout est stuffe sauf F5 et FA
//
// CRC  = CRC16 poly 0xA327 (reflechi) / init 0xFFFF / pas de xorout, calcule
//        sur [F5, LEN, CMD_HI, CMD_LO, payload…] — F5 et LEN inclus — puis
//        transmis little-endian.
// LEN  = taille totale de la trame **avant stuffing**. La trame transmise porte
//        la taille *apres* stuffing : l'emetteur calcule le CRC avec la valeur
//        provisoire, puis corrige LEN. Le CRC ne couvre donc jamais le LEN
//        reellement transmis (voir `parse`, qui reconstruit la valeur d'origine).
// Stuffing : tout octet >= 0xF0 devient F0 (octet - 0xF0).
//
// Parametres et decoupage confirmes sur le code de l'app officielle
// (SPX Fitness 1.1.5, `blue/tools/crc_tools.dart`), pas seulement deduits des
// captures.

import Foundation

public enum Proto {
    static let poly: UInt16 = 0xA327    // 0xE4C5 reflechi

    public static func crc16(_ msg: [UInt8]) -> UInt16 {
        var c: UInt16 = 0xFFFF
        for b in msg {
            c ^= UInt16(b)
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ poly : c >> 1 }
        }
        return c
    }

    public static func stuff(_ bytes: [UInt8]) -> [UInt8] {
        bytes.flatMap { $0 >= 0xF0 ? [0xF0, $0 - 0xF0] : [$0] }
    }

    public static func destuff(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0xF0, i + 1 < bytes.count {
                out.append(0xF0 &+ bytes[i + 1]); i += 2
            } else {
                out.append(bytes[i]); i += 1
            }
        }
        return out
    }

    public static func frame(cmd: UInt16, payload: [UInt8] = []) -> Data {
        let body = [UInt8(cmd >> 8), UInt8(cmd & 0xFF)] + payload
        let lenBeforeStuffing = UInt8(body.count + 5)   // F5 + LEN + body + CRC + FA
        let c = crc16([0xF5, lenBeforeStuffing] + body)
        let stuffed = stuff(body + [UInt8(c & 0xFF), UInt8(c >> 8)])
        let len = lenBeforeStuffing + UInt8(stuffed.count - body.count - 2)
        return Data([0xF5, len] + stuffed + [0xFA])
    }

    public struct Message {
        public let cmd: UInt16
        public let payload: [UInt8]
        public let crcValid: Bool
        /// Le champ LEN annonce correspond-il a la taille reellement recue.
        /// Le CRC ne le couvrant pas, c'est la seule facon de detecter une erreur dessus.
        public let lenValid: Bool
    }

    /// Decode une trame complete (F5…FA) deja reassemblee.
    public static func parse(_ f: [UInt8]) -> Message? {
        guard f.count >= 7, f.first == 0xF5, f.last == 0xFA else { return nil }
        let inner = destuff(Array(f[2..<(f.count - 1)]))
        guard inner.count >= 4 else { return nil }
        let body = Array(inner.dropLast(2))
        let got = UInt16(inner[inner.count - 2]) | (UInt16(inner[inner.count - 1]) << 8)
        // LEN tel qu'il etait au calcul du CRC, cad avant stuffing.
        let lenBeforeStuffing = UInt8(inner.count + 3)
        return Message(cmd: (UInt16(body[0]) << 8) | UInt16(body[1]),
                       payload: Array(body.dropFirst(2)),
                       crcValid: got == crc16([0xF5, lenBeforeStuffing] + body),
                       lenValid: Int(f[1]) == f.count)
    }

    // MARK: Commandes connues

    public static let handshake = frame(cmd: 0x0001)
    /// Egalement la requete de telemetrie : le tapis repond a chaque envoi.
    public static let heartbeat = frame(cmd: 0x0019)

    /// Sous-codes du 0x0015, tels que nommes dans l'app officielle.
    public enum Control: UInt8 {
        case stop = 0x00      // arret, compteurs remis a zero
        case setSpeed = 0x01
        case pause = 0x02     // pause, compteurs conserves
        case reverse = 0x03   // marche arriere — non teste sur le RM01
    }

    public static let stop = frame(cmd: 0x0015, payload: [Control.stop.rawValue, 0, 0])
    public static let pause = frame(cmd: 0x0015, payload: [Control.pause.rawValue, 0, 0])

    /// Plage reellement capturee sur le materiel. Au-dela, la trame reste valide
    /// mais le comportement du tapis n'est pas connu.
    public static let minSpeed = 0.2
    public static let maxSpeed = 3.8

    /// Le troisieme octet est l'inclinaison (0-10 sur les modeles motorises).
    /// Le RM01 n'en a pas ; l'app officielle envoie 0.
    public static func speed(_ mph: Double, incline: UInt8 = 0) -> Data {
        frame(cmd: 0x0015,
              payload: [Control.setSpeed.rawValue, UInt8((mph * 10).rounded()), incline])
    }

    public static let ackCmd: UInt16 = 0x00D0
    public static let telemetryCmd: UInt16 = 0x0019
    public static let unitCmd: UInt16 = 0x0013
    public static let vibrationCmd: UInt16 = 0x0016
    public static let countersCmd: UInt16 = 0x001A
    public static let serialCmd: UInt16 = 0x001D

    /// Regle l'unite d'affichage physique du tapis : 0 = metrique (km/h), 1 = imperial (mph).
    public static func setUnit(imperial: Bool) -> Data {
        frame(cmd: unitCmd, payload: [imperial ? 0x01 : 0x00])
    }

    /// Commande vibration (0 = arret, 1..4 = intensite selon modele).
    public static func setVibration(_ level: UInt8) -> Data {
        frame(cmd: vibrationCmd, payload: [level])
    }

    /// Requete des compteurs totaux (odometre) du tapis.
    public static let readCounters = frame(cmd: countersCmd)
    /// Requete du numero de serie du tapis.
    public static let readSerial = frame(cmd: serialCmd)
}

// MARK: - Telemetrie

extension Proto {

    /// Etat renvoye par le tapis, octet 2 du payload de telemetrie.
    public enum State: UInt8 {
        case stopped = 0x00        // veille, compteurs remis a zero
        case paused = 0x01         // veille, compteurs conserves
        case pausedClearing = 0x02 // veille, remise a zero differee
        case error = 0x03
        case unlocked = 0x04       // verrou de securite retire
        case decelerating = 0x0F
        case running = 0x10
        case countdown3 = 0x13
        case countdown2 = 0x12
        case countdown1 = 0x11
        case reverse = 0x20
        case vibration = 0x50
        case sleep = 0xF0          // ecran eteint
    }

    /// Payload du 0x0019 renvoye par le tapis : 17 octets.
    ///
    /// Les entiers 16 bits sont **big-endian**, contrairement au CRC.
    /// Les octets 0 et 15 sont lus mais inutilises par l'app officielle.
    public struct Telemetry: Equatable {
        public let safetyLock: UInt8
        public let state: State?
        public let handrail: UInt8
        /// 0 = metrique, 1 = imperial. Reglable via la commande 0x0013.
        public let imperial: Bool
        public let seconds: UInt16
        /// Unite non determinee statiquement — l'app de debug l'affiche brute.
        public let distanceRaw: UInt16
        public let kcalTenths: UInt16
        /// Compteur de pas du tapis. Il a donc bien un capteur.
        public let steps: UInt16
        public let speedTenths: UInt8
        public let incline: UInt8
        public let vibration: UInt8

        public var mph: Double { Double(speedTenths) / 10 }
        public var kcal: Double { Double(kcalTenths) / 10 }

        public init?(payload p: [UInt8]) {
            guard p.count >= 17 else { return nil }
            func be16(_ i: Int) -> UInt16 { (UInt16(p[i]) << 8) | UInt16(p[i + 1]) }
            safetyLock = p[1]
            state = State(rawValue: p[2])
            handrail = p[3]
            imperial = p[4] != 0
            seconds = be16(5)
            distanceRaw = be16(7)
            kcalTenths = be16(9)
            steps = be16(11)
            speedTenths = p[13]
            incline = p[14]
            vibration = p[16]
        }
    }

    public static func telemetry(_ m: Message) -> Telemetry? {
        guard m.cmd == telemetryCmd, m.crcValid else { return nil }
        return Telemetry(payload: m.payload)
    }
}

public func hex(_ d: [UInt8]) -> String { d.map { String(format: "%02X", $0) }.joined() }

/// Les trames depassent le MTU ATT (20 o utiles par defaut) et arrivent en
/// plusieurs notifications : on rebufferise et on decoupe sur F5 / LEN / FA.
public struct Reassembler {
    private var buf: [UInt8] = []

    public init() {}

    public mutating func push(_ chunk: [UInt8]) -> [[UInt8]] {
        buf += chunk
        var frames: [[UInt8]] = []
        while true {
            guard let start = buf.firstIndex(of: 0xF5) else { buf.removeAll(); break }
            if start > 0 { buf.removeFirst(start) }
            guard buf.count >= 2 else { break }
            let len = Int(buf[1])
            guard len >= 5, len <= 64 else { buf.removeFirst(); continue }  // LEN aberrant
            guard buf.count >= len else { break }                           // trame incomplete
            let f = Array(buf[0..<len])
            if f.last == 0xFA {
                frames.append(f); buf.removeFirst(len)
            } else {
                buf.removeFirst()                                           // faux depart
            }
        }
        return frames
    }
}

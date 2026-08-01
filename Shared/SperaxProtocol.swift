// Protocole BLE du tapis SPERAX_RM01 — source unique, partagee par l'app iOS
// et les outils de reverse en ligne de commande.
//
// Trame :  F5  [LEN]  [CMD_HI CMD_LO]  [payload…]  [CRC lo,hi stuffe]  FA
//
// LEN  = taille totale de la trame, F5 et FA inclus, stuffing compte.
// CRC  = CRC16 poly 0xE4C5 / init 0xA240 / xorout 0xF597 / refin / refout,
//        calcule sur [CMD_HI, CMD_LO, payload…] UNIQUEMENT : F5 et LEN sont
//        exclus. Une erreur sur LEN ne fait donc pas echouer le CRC.
// Stuffing : tout octet >= 0xF0 devient F0 (octet - 0xF0).

import Foundation

public enum Proto {
    // constantes sous forme reflechie (implementation LSB-first)
    static let poly: UInt16 = 0xA327    // 0xE4C5 reflechi
    static let initv: UInt16 = 0x0245   // 0xA240 reflechi
    static let xorout: UInt16 = 0xF597

    public static func crc16(_ msg: [UInt8]) -> UInt16 {
        var c = initv
        for b in msg {
            c ^= UInt16(b)
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ poly : c >> 1 }
        }
        return c ^ xorout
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
        let c = crc16(body)
        let tail = stuff([UInt8(c & 0xFF), UInt8(c >> 8)])
        return Data([0xF5, UInt8(3 + body.count + tail.count)] + body + tail + [0xFA])
    }

    public struct Message {
        public let cmd: UInt16
        public let payload: [UInt8]
        public let crcValid: Bool
    }

    /// Decode une trame complete (F5…FA) deja reassemblee.
    public static func parse(_ f: [UInt8]) -> Message? {
        guard f.count >= 7, f.first == 0xF5, f.last == 0xFA else { return nil }
        let inner = destuff(Array(f[2..<(f.count - 1)]))
        guard inner.count >= 4 else { return nil }
        let body = Array(inner.dropLast(2))
        let got = UInt16(inner[inner.count - 2]) | (UInt16(inner[inner.count - 1]) << 8)
        return Message(cmd: (UInt16(body[0]) << 8) | UInt16(body[1]),
                       payload: Array(body.dropFirst(2)),
                       crcValid: got == crc16(body))
    }

    // MARK: Commandes connues

    public static let handshake = frame(cmd: 0x0001)
    public static let heartbeat = frame(cmd: 0x0019)
    public static let stop = frame(cmd: 0x0015, payload: [0x02, 0x00, 0x00])

    /// Plage reellement capturee sur le materiel. Au-dela, la trame reste valide
    /// mais le comportement du tapis n'est pas connu.
    public static let minSpeed = 0.2
    public static let maxSpeed = 3.8

    public static func speed(_ mph: Double) -> Data {
        frame(cmd: 0x0015, payload: [0x01, UInt8((mph * 10).rounded()), 0x00])
    }

    public static let ackCmd: UInt16 = 0x00D0
    public static let telemetryCmd: UInt16 = 0x0019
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

// Verifie le protocole contre les trames reellement capturees.
//   swiftc -O Shared/SperaxProtocol.swift test/main.swift -o sperax-test && ./sperax-test

import Foundation

let captured = """
F50A0015010200BE98FA
F50A00150103002B71FA
F50A00150104005E61FA
F50A0015010500CB88FA
F50B00150106003BF004FA
F50A0015010700AE1DFA
F50A0015010800D1D4FA
F50A0015010900443DFA
F50A0015010A00B441FA
F50A0015010B0021A8FA
F50A0015010C0054B8FA
F50A0015010D00C151FA
F50A0015010E00312DFA
F50A0015010F00A4C4FA
F50B001501100080F009FA
F50A00150111001510FA
F50A0015011200E56CFA
F50A00150113007085FA
F50A00150114000595FA
F50A00150115 00907CFA
F50A00150116006000FA
F50B0015011700F005E9FA
F50A00150118008A20FA
F50A00150119001FC9FA
F50A0015011A00EFB5FA
F50A0015011B007A5CFA
F50A0015011C000F4CFA
F50A0015011D009AA5FA
F50A0015011E006AD9FA
F50B0015011F00F00F30FA
F50A001501200022A3FA
F50A0015012100B74AFA
F50A00150122004736FA
F50A0015012300D2DFFA
F50A0015012400A7CFFA
F50A00150125003226FA
F50A0015012600C25AFA
F5080019F00A59FA
F507000126D8FA
F50B00D0150100F00FD5FA
F50A0015020000C319FA
F50A0015000000D301FA
""".split(separator: "\n").map { $0.replacingOccurrences(of: " ", with: "") }

func bytes(_ h: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = h.startIndex
    while i < h.endIndex, let j = h.index(i, offsetBy: 2, limitedBy: h.endIndex) {
        out.append(UInt8(h[i..<j], radix: 16)!); i = j
    }
    return out
}

var failures = 0
func check(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  FAIL  \(what)") }
}

// 1. Chaque trame capturee est regeneree a l'octet pres depuis (cmd, payload).
print("1. regeneration des trames capturees")
for h in captured {
    let f = bytes(h)
    let inner = Proto.destuff(Array(f[2..<(f.count - 1)]))
    let body = Array(inner.dropLast(2))
    let cmd = (UInt16(body[0]) << 8) | UInt16(body[1])
    let rebuilt = [UInt8](Proto.frame(cmd: cmd, payload: Array(body.dropFirst(2))))
    check(rebuilt == f, "\(h) -> \(hex(rebuilt))")
}
print("   \(captured.count) trames, \(failures) echec(s)")

// 2. Les helpers produisent bien les trames de la capture.
print("2. helpers")
check([UInt8](Proto.heartbeat) == bytes("F5080019F00A59FA"), "heartbeat")
check([UInt8](Proto.handshake) == bytes("F507000126D8FA"), "handshake")
// Les deux trames captees comme « stop » sont en fait deux commandes distinctes,
// nommees ainsi dans l'app officielle : 0x00 arrete et remet les compteurs a
// zero, 0x02 met en pause en les conservant.
check([UInt8](Proto.stop) == bytes("F50A0015000000D301FA"), "stop")
check([UInt8](Proto.pause) == bytes("F50A0015020000C319FA"), "pause")
check([UInt8](Proto.speed(0.2)) == bytes("F50A0015010200BE98FA"), "0.2 mph")
check([UInt8](Proto.speed(3.8)) == bytes("F50A0015012600C25AFA"), "3.8 mph")
check([UInt8](Proto.speed(0.6)) == bytes("F50B00150106003BF004FA"), "0.6 mph (stuffe)")
check([UInt8](Proto.speed(3.1)) == bytes("F50B0015011F00F00F30FA"), "3.1 mph (double stuff)")

// 3. Reassemblage : un flux concatene decoupe en chunks de 20 o (MTU ATT par
//    defaut) doit ressortir exactement comme les trames d'origine.
print("3. reassemblage sur fragmentation MTU 20 o")
let stream = captured.flatMap { bytes($0) }
for mtu in [1, 3, 20, 23, 64, 512] {
    var r = Reassembler()
    var got: [[UInt8]] = []
    for chunk in stride(from: 0, to: stream.count, by: mtu) {
        got += r.push(Array(stream[chunk..<min(chunk + mtu, stream.count)]))
    }
    check(got.map { hex($0) } == captured, "mtu=\(mtu) : \(got.count)/\(captured.count) trames")
}

// 4. Le reassembleur resiste au bruit (octets parasites entre trames).
print("4. resistance au bruit")
var noisy: [UInt8] = []
for h in captured { noisy += [0x00, 0xAB] + bytes(h) }
var r2 = Reassembler()
var got2: [[UInt8]] = []
for chunk in stride(from: 0, to: noisy.count, by: 20) {
    got2 += r2.push(Array(noisy[chunk..<min(chunk + 20, noisy.count)]))
}
check(got2.map { hex($0) } == captured, "flux bruite : \(got2.count)/\(captured.count)")

// 5. parse() valide le CRC et le LEN de chaque trame capturee, et une
//    alteration d'un seul octet doit etre detectee.
print("5. validation par parse()")
for h in captured {
    guard let m = Proto.parse(bytes(h)) else { check(false, "parse nil sur \(h)"); continue }
    check(m.crcValid, "CRC refuse a tort sur \(h)")
    check(m.lenValid, "LEN refuse a tort sur \(h)")
}
for h in captured {
    var f = bytes(h)
    f[4] = f[4] &+ 1                                    // un octet de payload altere
    check(Proto.parse(f)?.crcValid == false, "CRC accepte a tort une trame altere : \(hex(f))")
}
do {                                                     // LEN altere : CRC muet, lenValid non
    var f = bytes("F50A0015010E00312DFA")
    f[1] = 0x0C
    let m = Proto.parse(f)
    check(m?.crcValid == true, "le CRC ne couvre pas le LEN transmis, il doit rester valide")
    check(m?.lenValid == false, "LEN incoherent non detecte")
}

// 6. Telemetrie 0x0019 : 17 octets de payload, champs 16 bits big-endian.
print("6. telemetrie 0x0019")
let payload: [UInt8] = [0x00,          // 0  inutilise
                        0x01,          // 1  verrou de securite
                        0x10,          // 2  etat = running
                        0x00,          // 3  main courante
                        0x01,          // 4  unites imperiales
                        0x01, 0x2C,    // 5-6   temps = 300 s
                        0x03, 0xE8,    // 7-8   distance brute = 1000
                        0x00, 0x7B,    // 9-10  kcal x10 = 12,3
                        0x04, 0xD2,    // 11-12 pas = 1234
                        0x0E,          // 13    vitesse x10 = 1,4
                        0x00,          // 14    inclinaison
                        0x00,          // 15    inutilise
                        0x02]          // 16    palier de vibration
let tFrame = [UInt8](Proto.frame(cmd: Proto.telemetryCmd, payload: payload))
check(tFrame[1] == UInt8(tFrame.count), "LEN 0x\(String(format: "%02X", tFrame[1])) != taille \(tFrame.count)")
check(tFrame.count == 0x18, "taille attendue 0x18 (celle des trames captees), obtenue 0x\(String(format: "%02X", tFrame.count))")
check(tFrame.count > 20, "depasse bien le MTU par defaut -> 2 notifications")

if let m = Proto.parse(tFrame), let t = Proto.telemetry(m) {
    check(t.state == .running, "etat")
    check(t.imperial, "unites")
    check(t.seconds == 300, "temps \(t.seconds)")
    check(t.distanceRaw == 1000, "distance \(t.distanceRaw)")
    check(t.kcal == 12.3, "kcal \(t.kcal)")
    check(t.steps == 1234, "pas \(t.steps)")
    check(t.mph == 1.4, "vitesse \(t.mph)")
    check(t.vibration == 2, "vibration")
} else {
    check(false, "telemetrie non decodee")
}

// 7. Le champ LEN doit egaler la taille reelle sur toute trame generee.
print("7. coherence du LEN sur toute la plage")
for v in stride(from: 0.2, through: 3.8, by: 0.1) {
    let f = [UInt8](Proto.speed(v))
    check(f[1] == UInt8(f.count), "LEN incoherent a \(v) mph : \(hex(f))")
    check(Proto.parse(f)?.crcValid == true, "CRC non reproductible a \(v) mph")
}

// 8. Nouvelles commandes protocole (0x0013, 0x0016, 0x001A, 0x001D).
print("8. commandes protocole etendues")
for (label, data, expectedCmd) in [
    ("setUnit metric", Proto.setUnit(imperial: false), Proto.unitCmd),
    ("setUnit imperial", Proto.setUnit(imperial: true), Proto.unitCmd),
    ("setVibration 1", Proto.setVibration(1), Proto.vibrationCmd),
    ("readCounters", Proto.readCounters, Proto.countersCmd),
    ("readSerial", Proto.readSerial, Proto.serialCmd),
] {
    let f = [UInt8](data)
    let m = Proto.parse(f)
    check(m?.crcValid == true && m?.lenValid == true && m?.cmd == expectedCmd, label)
}

print(failures == 0 ? "\nTOUT PASSE" : "\n\(failures) ECHEC(S)")
exit(failures == 0 ? 0 : 1)

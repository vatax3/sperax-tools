// Verifie le protocole contre les trames reellement capturees.
//   swiftc -O Protocol.swift test/main.swift -o sperax-test && ./sperax-test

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
check([UInt8](Proto.stop) == bytes("F50A0015020000C319FA"), "stop")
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

// 5. Une trame telemetrie plausible (cmd 0019, 17 o de payload) fait bien la
//    taille LEN=0x18 observee dans la capture, et depasse le MTU de 20 o.
print("5. hypothese telemetrie")
let telem = [UInt8](Proto.frame(cmd: 0x0019, payload: [UInt8](repeating: 0x11, count: 17)))
check(telem[1] == UInt8(telem.count), "champ LEN 0x\(String(format: "%02X", telem[1])) != taille reelle \(telem.count)")
check(telem.count == 0x18, "taille attendue 0x18, obtenue 0x\(String(format: "%02X", telem.count))")
check(telem.count > 20, "depasse bien le MTU par defaut -> 2 notifications")

// le champ LEN doit egaler la taille reelle sur toute trame generee
for v in stride(from: 0.2, through: 3.8, by: 0.1) {
    let f = [UInt8](Proto.speed(v))
    check(f[1] == UInt8(f.count), "LEN incoherent a \(v) mph : \(hex(f))")
}

print(failures == 0 ? "\nTOUT PASSE" : "\n\(failures) ECHEC(S)")
exit(failures == 0 ? 0 : 1)

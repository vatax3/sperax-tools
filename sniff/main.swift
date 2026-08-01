import Foundation
import CoreBluetooth

// MARK: - Decodage

func describe(_ f: [UInt8], previous: [UInt8]?) -> String {
    guard let m = Proto.parse(f) else { return "  trame illisible\n" }
    var s = "  cmd=0x\(String(format: "%04X", m.cmd))  crc=\(m.crcValid ? "OK" : "BAD")"
    s += m.lenValid ? "\n" : "  LEN=INCOHERENT\n"
    s += "  payload(\(m.payload.count)) \(hex(m.payload))\n"
    if let t = Proto.telemetry(m) {
        s += String(format: "  etat=%@ vitesse=%.1f pas=%d temps=%ds distance=%d kcal=%.1f"
                    + " inclinaison=%d vibration=%d verrou=%d main-courante=%d unite=%@\n",
                    t.state.map(String.init(describing:)) ?? "0x\(String(format: "%02X", m.payload[2]))",
                    t.mph, Int(t.steps), Int(t.seconds), Int(t.distanceRaw), t.kcal,
                    Int(t.incline), Int(t.vibration), Int(t.safetyLock), Int(t.handrail),
                    t.imperial ? "imperial" : "metrique")
    }
    // met en evidence les octets qui ont bouge depuis la trame precedente de meme cmd
    if let p = previous, p.count == m.payload.count, p != m.payload {
        s += "  change      " + zip(p, m.payload).map { $0 == $1 ? "  " : "^^" }.joined(separator: " ") + "\n"
        for (i, (a, b)) in zip(p, m.payload).enumerated() where a != b {
            s += "    [\(i)] 0x\(String(format: "%02X", a)) -> 0x\(String(format: "%02X", b))  (\(a) -> \(b))\n"
        }
    }
    return s
}

// MARK: - BLE

final class Sniffer: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let svc = CBUUID(string: "FFF0")
    let notifyUUID = CBUUID(string: "FFF1")
    let writeUUID = CBUUID(string: "FFF2")

    var central: CBCentralManager!
    var peripheral: CBPeripheral?
    var writeChar: CBCharacteristic?
    var reasm = Reassembler()
    var lastPayload: [UInt16: [UInt8]] = [:]
    var timer: DispatchSourceTimer?
    let start = Date()

    func log(_ s: String) {
        print(String(format: "[%7.3f] %@", Date().timeIntervalSince(start), s))
    }

    func run() {
        central = CBCentralManager(delegate: self, queue: nil)
        readStdin()
        RunLoop.main.run()
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            log("scan de SPERAX_RM01…")
            c.scanForPeripherals(withServices: nil)
        case .unauthorized:
            log("Bluetooth non autorise — Reglages > Confidentialite > Bluetooth, autoriser le Terminal")
            exit(1)
        case .poweredOff:
            log("Bluetooth eteint"); exit(1)
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData d: [String: Any], rssi: NSNumber) {
        let name = (d[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard name.uppercased().contains("SPERAX") else { return }
        log("trouve \"\(name)\" rssi=\(rssi) — connexion")
        c.stopScan()
        peripheral = p
        p.delegate = self
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        log("connecte — decouverte GATT")
        p.discoverServices([svc])
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("deconnecte \(error.map { ": \($0.localizedDescription)" } ?? "")")
        timer?.cancel()
        exit(0)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid == svc {
            p.discoverCharacteristics([notifyUUID, writeUUID], for: s)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == notifyUUID {
                p.setNotifyValue(true, for: ch)
                log("souscrit a FFF1")
            }
            if ch.uuid == writeUUID { writeChar = ch }
        }
        guard let w = writeChar else { return }
        log("MTU utile = \(p.maximumWriteValueLength(for: .withoutResponse)) o")
        log("handshake -> \(hex([UInt8](Proto.handshake)))")
        p.writeValue(Proto.handshake, for: w, type: .withoutResponse)
        startHeartbeat()
        print("\n  Commandes : \"1.4\" regle la vitesse · \"s\" stop · \"q\" quitte\n")
    }

    func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in
            guard let self, let p = self.peripheral, let w = self.writeChar else { return }
            p.writeValue(Proto.heartbeat, for: w, type: .withoutResponse)
        }
        t.resume()
        timer = t
        log("heartbeat demarre (250 ms)")
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let v = ch.value else { return }
        let chunk = [UInt8](v)
        log("<< chunk \(chunk.count) o  \(hex(chunk))")
        for f in reasm.push(chunk) {
            let inner = Proto.destuff(Array(f[2..<(f.count - 1)]))
            let cmd = inner.count >= 2 ? (UInt16(inner[0]) << 8) | UInt16(inner[1]) : 0
            let body = Array(inner.dropLast(2))
            let payload = Array(body.dropFirst(2))
            print("  ── trame \(f.count) o  \(hex(f))")
            print(describe(f, previous: lastPayload[cmd]), terminator: "")
            lastPayload[cmd] = payload
        }
    }

    func send(_ d: Data, _ label: String) {
        guard let p = peripheral, let w = writeChar else { log("pas connecte"); return }
        log(">> \(label)  \(hex([UInt8](d)))")
        p.writeValue(d, for: w, type: .withoutResponse)
    }

    func readStdin() {
        DispatchQueue.global().async {
            while let line = readLine() {
                let s = line.trimmingCharacters(in: .whitespaces).lowercased()
                DispatchQueue.main.async {
                    if s == "q" { self.timer?.cancel(); exit(0) }
                    else if s == "s" { self.send(Proto.stop, "stop") }
                    else if let v = Double(s) { self.send(Proto.speed(v), "vitesse \(v) mph") }
                    else if s.hasPrefix("raw ") {
                        let h = String(s.dropFirst(4)).replacingOccurrences(of: " ", with: "")
                        var b: [UInt8] = []
                        var i = h.startIndex
                        while i < h.endIndex, let j = h.index(i, offsetBy: 2, limitedBy: h.endIndex) {
                            b.append(UInt8(h[i..<j], radix: 16) ?? 0); i = j
                        }
                        self.send(Data(b), "raw")
                    }
                }
            }
        }
    }
}

setbuf(stdout, nil)
Sniffer().run()

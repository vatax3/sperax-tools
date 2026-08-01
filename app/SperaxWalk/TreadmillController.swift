import Foundation
import CoreBluetooth

/// Pilote le tapis SPERAX_RM01 en BLE.
///
/// Cycle de vie : scan -> connexion -> decouverte GATT -> souscription FFF1 ->
/// handshake 0x0001 -> heartbeat 0x0019 toutes les 250 ms. Le tapis coupe la
/// liaison si le heartbeat s'arrete (watchdog), ce qui sert aussi de securite :
/// si l'app plante ou que le telephone s'eloigne, le tapis s'arrete seul.
@MainActor
final class TreadmillController: NSObject, ObservableObject {

    enum State: Equatable {
        case bluetoothOff, unauthorized, scanning, connecting, ready, disconnected(String?)

        var label: String {
            switch self {
            case .bluetoothOff: return "Bluetooth éteint"
            case .unauthorized: return "Bluetooth non autorisé"
            case .scanning: return "Recherche du tapis…"
            case .connecting: return "Connexion…"
            case .ready: return "Connecté"
            case .disconnected(let e): return e.map { "Déconnecté : \($0)" } ?? "Déconnecté"
            }
        }
    }

    @Published private(set) var state: State = .scanning
    /// Vitesse demandee au tapis, en mph. 0 = arrete.
    @Published private(set) var speed: Double = 0
    /// Derniere trame recue, pour le panneau de diagnostic.
    @Published private(set) var lastFrame: String = ""
    /// Derniere telemetrie decodee (cmd 0x0019), rafraichie a chaque heartbeat.
    @Published private(set) var telemetry: Proto.Telemetry?

    var isReady: Bool { state == .ready }

    private let serviceUUID = CBUUID(string: "FFF0")
    private let notifyUUID = CBUUID(string: "FFF1")
    private let writeUUID = CBUUID(string: "FFF2")

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var reassembler = Reassembler()
    private var heartbeat: Timer?

    /// Appele a chaque changement de vitesse effectif, pour l'enregistreur de seance.
    var onSpeedChange: ((Double) -> Void)?
    /// Appele a chaque trame de telemetrie valide (~4 fois par seconde).
    var onTelemetry: ((Proto.Telemetry) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: Commandes

    func setSpeed(_ mph: Double) {
        let clamped = min(max(mph, Proto.minSpeed), Proto.maxSpeed)
        guard isReady else { return }
        send(Proto.speed(clamped))
        speed = clamped
        onSpeedChange?(clamped)
    }

    /// Arret complet : le tapis remet ses propres compteurs a zero.
    /// `WorkoutRecorder` cumule les pas par-dessus ces remises a zero.
    func stop() {
        guard isReady else { return }
        send(Proto.stop)
        speed = 0
        onSpeedChange?(0)
    }

    /// Pause : le tapis conserve ses compteurs.
    func pause() {
        guard isReady else { return }
        send(Proto.pause)
        speed = 0
        onSpeedChange?(0)
    }

    func reconnect() {
        guard central.state == .poweredOn else { return }
        state = .scanning
        central.scanForPeripherals(withServices: nil)
    }

    private func send(_ data: Data) {
        guard let p = peripheral, let w = writeChar else { return }
        p.writeValue(data, for: w, type: .withoutResponse)
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(Proto.heartbeat) }
        }
        RunLoop.main.add(t, forMode: .common)   // continue pendant le scroll de l'UI
        heartbeat = t
    }

    private func teardown(_ reason: String?) {
        heartbeat?.invalidate()
        heartbeat = nil
        writeChar = nil
        reassembler = Reassembler()
        telemetry = nil
        if speed != 0 { speed = 0; onSpeedChange?(0) }
        state = .disconnected(reason)
    }
}

// MARK: - CBCentralManagerDelegate

extension TreadmillController: CBCentralManagerDelegate {

    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            switch c.state {
            case .poweredOn:
                state = .scanning
                c.scanForPeripherals(withServices: nil)
            case .poweredOff: teardown(nil); state = .bluetoothOff
            case .unauthorized: state = .unauthorized
            default: break
            }
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                                    advertisementData d: [String: Any], rssi: NSNumber) {
        let name = (d[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard name.uppercased().contains("SPERAX") else { return }
        MainActor.assumeIsolated {
            c.stopScan()
            peripheral = p
            p.delegate = self
            state = .connecting
            c.connect(p)
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated { p.discoverServices([serviceUUID]) }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated { teardown(error?.localizedDescription) }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            teardown(error?.localizedDescription)
            c.scanForPeripherals(withServices: nil)   // reconnexion automatique
            state = .scanning
        }
    }
}

// MARK: - CBPeripheralDelegate

extension TreadmillController: CBPeripheralDelegate {

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            for s in p.services ?? [] where s.uuid == serviceUUID {
                p.discoverCharacteristics([notifyUUID, writeUUID], for: s)
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            for ch in s.characteristics ?? [] {
                if ch.uuid == notifyUUID { p.setNotifyValue(true, for: ch) }
                if ch.uuid == writeUUID { writeChar = ch }
            }
            guard writeChar != nil else { return }
            send(Proto.handshake)
            startHeartbeat()
            state = .ready
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic,
                                error: Error?) {
        guard let v = ch.value else { return }
        MainActor.assumeIsolated {
            for f in reassembler.push([UInt8](v)) {
                lastFrame = hex(f)
                guard let m = Proto.parse(f), m.crcValid else { continue }
                if let t = Proto.telemetry(m) {
                    telemetry = t
                    onTelemetry?(t)
                }
            }
        }
    }
}

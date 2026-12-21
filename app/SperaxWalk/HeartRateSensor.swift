import CoreBluetooth
import Foundation

/// Client BLE standard pour le profil Heart Rate Service (0x180D / 0x2A37).
///
/// Fonctionne avec un Fitbit Air (mode « Partage de frequence cardiaque »
/// active), une ceinture cardio (Polar, Garmin, Wahoo...) ou tout brassard BLE
/// standard. L'app etant deja en `bluetooth-central`, la lecture survit en
/// arriere-plan.
@MainActor
final class HeartRateSensor: NSObject, ObservableObject {

    struct Discovered: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    enum State: Equatable {
        case idle, scanning, connecting, connected(String), disconnected(String?)

        var label: String {
            switch self {
            case .idle: return "Inactif"
            case .scanning: return "Recherche…"
            case .connecting: return "Connexion…"
            case .connected(let n): return "Connecté : \(n)"
            case .disconnected(let e): return e.map { "Déconnecté : \($0)" } ?? "Déconnecté"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var discovered: [Discovered] = []
    @Published private(set) var heartRate: Double?
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var savedName: String?
    /// Detail technique (service 180D, abonnement 2A37, derniere trame brute).
    @Published private(set) var diagnostic: String = ""

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var onHeartRate: ((Double) -> Void)?

    private let hrServiceUUID = CBUUID(string: "180D")
    private let hrMeasurementUUID = CBUUID(string: "2A37")
    private let batteryServiceUUID = CBUUID(string: "180F")
    private let batteryLevelUUID = CBUUID(string: "2A19")

    private enum Keys {
        static let peripheralID = "cardioBLE.peripheralUUID"
        static let peripheralName = "cardioBLE.peripheralName"
    }

    private var central: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var shouldScanWhenReady = false

    override init() {
        super.init()
        savedName = UserDefaults.standard.string(forKey: Keys.peripheralName)
        central = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey:
                        "com.valentin.SperaxWalk.hrSensor"])
    }

    // MARK: Actions

    func startScanning() {
        discovered = []
        guard central.state == .poweredOn else {
            shouldScanWhenReady = true
            return
        }
        state = .scanning
        // Aussi lister les capteurs 0x180D deja connectes au systeme (ex. Fitbit Air).
        for p in central.retrieveConnectedPeripherals(withServices: [hrServiceUUID]) {
            register(p, name: p.name ?? "Capteur cardio", rssi: 0)
        }
        central.scanForPeripherals(withServices: [hrServiceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScanning() {
        shouldScanWhenReady = false
        central.stopScan()
        if case .scanning = state { state = .idle }
    }

    func connect(id: UUID) {
        guard let p = peripheralsByID[id] else { return }
        stopScanning()
        if let old = activePeripheral, old.identifier != id {
            central.cancelPeripheralConnection(old)
        }
        activePeripheral = p
        p.delegate = self
        state = .connecting
        UserDefaults.standard.set(id.uuidString, forKey: Keys.peripheralID)
        let name = p.name ?? discovered.first(where: { $0.id == id })?.name ?? "Capteur cardio"
        UserDefaults.standard.set(name, forKey: Keys.peripheralName)
        savedName = name
        central.connect(p)
    }

    /// Reconnecte automatiquement le dernier capteur cardio memorise.
    func reconnectSaved() {
        guard central.state == .poweredOn, activePeripheral == nil,
              let raw = UserDefaults.standard.string(forKey: Keys.peripheralID),
              let uuid = UUID(uuidString: raw) else { return }
        if let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripheralsByID[uuid] = p
            activePeripheral = p
            p.delegate = self
            state = .connecting
            central.connect(p)
        }
    }

    func disconnect() {
        stopScanning()
        if let p = activePeripheral {
            central.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        heartRate = nil
        batteryLevel = nil
        state = .idle
    }

    func forgetSaved() {
        disconnect()
        UserDefaults.standard.removeObject(forKey: Keys.peripheralID)
        UserDefaults.standard.removeObject(forKey: Keys.peripheralName)
        savedName = nil
    }

    // MARK: Decodage 0x2A37 (Bluetooth SIG Heart Rate Measurement)

    /// Bit 0 des flags : 0 = BPM sur 8 bits, 1 = BPM sur 16 bits little-endian.
    static func parseHeartRate(_ data: Data) -> Double? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        let is16Bit = (bytes[0] & 0x01) != 0
        if is16Bit {
            guard bytes.count >= 3 else { return nil }
            let val = UInt16(bytes[1]) | (UInt16(bytes[2]) << 8)
            return val > 0 ? Double(val) : nil
        } else {
            return bytes[1] > 0 ? Double(bytes[1]) : nil
        }
    }

    private func register(_ p: CBPeripheral, name: String, rssi: Int) {
        peripheralsByID[p.identifier] = p
        let entry = Discovered(id: p.identifier, name: name, rssi: rssi)
        if let idx = discovered.firstIndex(where: { $0.id == p.identifier }) {
            discovered[idx] = entry
        } else {
            discovered.append(entry)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension HeartRateSensor: CBCentralManagerDelegate {
    nonisolated func centralManager(_ c: CBCentralManager,
                                    willRestoreState dict: [String: Any]) {
        MainActor.assumeIsolated {
            guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
                    as? [CBPeripheral], let p = restored.first else { return }
            activePeripheral = p
            peripheralsByID[p.identifier] = p
            p.delegate = self
            state = p.state == .connected ? .connecting : .idle
        }
    }

    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            guard c.state == .poweredOn else {
                if case .connected = state { state = .disconnected(nil) }
                heartRate = nil
                return
            }
            if let p = activePeripheral, p.state == .connected {
                p.discoverServices([hrServiceUUID, batteryServiceUUID])
                return
            }
            if shouldScanWhenReady {
                shouldScanWhenReady = false
                startScanning()
            } else {
                reconnectSaved()
            }
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                                    advertisementData d: [String: Any], rssi: NSNumber) {
        let name = (d[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "Capteur cardio"
        MainActor.assumeIsolated {
            register(p, name: name, rssi: rssi.intValue)
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            state = .connected(p.name ?? savedName ?? "Capteur cardio")
            p.discoverServices([hrServiceUUID, batteryServiceUUID])
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            heartRate = nil
            state = .disconnected(error?.localizedDescription)
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            heartRate = nil
            batteryLevel = nil
            if activePeripheral?.identifier == p.identifier {
                state = .disconnected(error?.localizedDescription)
                // Reconnexion automatique tant que le capteur reste memorise.
                if UserDefaults.standard.string(forKey: Keys.peripheralID) == p.identifier.uuidString {
                    c.connect(p)
                }
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension HeartRateSensor: CBPeripheralDelegate {
    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                diagnostic = "Erreur services : \(error.localizedDescription)"
                return
            }
            let services = p.services ?? []
            if !services.contains(where: { $0.uuid == hrServiceUUID }) {
                diagnostic = "Service cardio 0x180D absent sur ce périphérique"
            } else {
                diagnostic = "Service 0x180D trouvé, lecture des caractéristiques…"
            }
            for s in services {
                if s.uuid == hrServiceUUID {
                    p.discoverCharacteristics([hrMeasurementUUID], for: s)
                } else if s.uuid == batteryServiceUUID {
                    p.discoverCharacteristics([batteryLevelUUID], for: s)
                }
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                diagnostic = "Erreur caractéristiques : \(error.localizedDescription)"
                return
            }
            for ch in s.characteristics ?? [] {
                if ch.uuid == hrMeasurementUUID {
                    diagnostic = "Abonnement 0x2A37…"
                    p.setNotifyValue(true, for: ch)
                    if ch.properties.contains(.read) { p.readValue(for: ch) }
                } else if ch.uuid == batteryLevelUUID {
                    p.readValue(for: ch)
                }
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral,
                                didUpdateNotificationStateFor ch: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            guard ch.uuid == hrMeasurementUUID else { return }
            if let error {
                diagnostic = "Abonnement 0x2A37 refusé : \(error.localizedDescription)"
            } else if ch.isNotifying {
                diagnostic = "Abonné à 0x2A37 · en attente de mesure (activez « Partage FC » sur Fitbit)"
            } else {
                diagnostic = "Notifications 0x2A37 inactives"
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                if ch.uuid == hrMeasurementUUID {
                    diagnostic = "Erreur lecture 0x2A37 : \(error.localizedDescription)"
                }
                return
            }
            guard let v = ch.value else { return }
            if ch.uuid == hrMeasurementUUID {
                let rawHex = v.map { String(format: "%02X", $0) }.joined(separator: " ")
                if let bpm = Self.parseHeartRate(v) {
                    heartRate = bpm
                    diagnostic = "Trame 0x2A37 : \(rawHex) (\(Int(bpm.rounded())) bpm)"
                    onHeartRate?(bpm)
                } else {
                    diagnostic = "Trame 0x2A37 : \(rawHex) (0 bpm / capteur non prêt)"
                }
            } else if ch.uuid == batteryLevelUUID, let first = v.first {
                batteryLevel = Int(first)
            }
        }
    }
}

import CoreBluetooth
import Foundation

/// Pont BLE Fitness Machine Service (FTMS, 0x1826) : expose le tapis Sperax
/// comme un tapis de course Bluetooth standard pour Zwift, Kinomap, etc.
///
/// Caracteristiques publiees :
/// - 0x2ACC : Fitness Machine Feature (lecture)
/// - 0x2ACD : Treadmill Data (notifications ~1 Hz : vitesse, distance, duree)
/// - 0x2AD4 : Supported Speed Range (lecture)
/// - 0x2AD9 : Fitness Machine Control Point (ecriture + indications : vitesse, start, pause/stop)
@MainActor
final class FTMSBridge: NSObject, ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            isEnabled ? start() : stop()
        }
    }
    @Published private(set) var statusLabel = "Désactivé"
    @Published private(set) var subscriberCount = 0

    var onSetSpeedMph: ((Double) -> Void)?
    var onResume: (() -> Void)?
    var onPause: (() -> Void)?
    var onStop: (() -> Void)?

    private enum Keys { static let enabled = "integrations.ftmsActif" }

    private let ftmsServiceUUID = CBUUID(string: "1826")
    private let featureUUID = CBUUID(string: "2ACC")
    private let treadmillDataUUID = CBUUID(string: "2ACD")
    private let speedRangeUUID = CBUUID(string: "2AD4")
    private let controlPointUUID = CBUUID(string: "2AD9")

    private var peripheral: CBPeripheralManager?
    private var treadmillDataChar: CBMutableCharacteristic?
    private var controlPointChar: CBMutableCharacteristic?
    private var serviceAdded = false
    private var lastBroadcast = Date.distantPast

    override init() {
        isEnabled = UserDefaults.standard.bool(forKey: Keys.enabled)
        super.init()
        if isEnabled { start() }
    }

    func start() {
        guard peripheral == nil else {
            if peripheral?.state == .poweredOn { publishIfNeeded() }
            return
        }
        statusLabel = "Démarrage…"
        peripheral = CBPeripheralManager(delegate: self, queue: .main)
    }

    func stop() {
        peripheral?.stopAdvertising()
        peripheral?.removeAllServices()
        peripheral = nil
        treadmillDataChar = nil
        controlPointChar = nil
        serviceAdded = false
        subscriberCount = 0
        statusLabel = "Désactivé"
    }

    /// Pousse les donnees FTMS Treadmill Data (0x2ACD) au maximum 1 fois/seconde.
    func broadcast(mph: Double, totalMeters: Double, elapsedSeconds: TimeInterval) {
        guard isEnabled, subscriberCount > 0,
              let pm = peripheral, let ch = treadmillDataChar,
              Date().timeIntervalSince(lastBroadcast) >= 1.0 else { return }
        lastBroadcast = Date()
        let payload = Self.encodeTreadmillData(mph: mph, totalMeters: totalMeters,
                                               elapsedSeconds: elapsedSeconds)
        pm.updateValue(payload, for: ch, onSubscribedCentrals: nil)
    }

    // MARK: Encodage FTMS (Bluetooth SIG)

    /// 0x2ACD Treadmill Data :
    /// Flags (UInt16 LE) : bit 0 = 0 (Instantaneous Speed present),
    /// bit 2 = 1 (Total Distance present, uint24 m),
    /// bit 10 = 1 (Elapsed Time present, uint16 s).
    static func encodeTreadmillData(mph: Double, totalMeters: Double,
                                    elapsedSeconds: TimeInterval) -> Data {
        let flags: UInt16 = (1 << 2) | (1 << 10)
        let kmh = max(0, mph * Units.kmPerMile)
        let speed01 = UInt16(min(Double(UInt16.max), (kmh * 100).rounded()))
        let dist = UInt32(max(0, min(16_777_215, totalMeters.rounded())))
        let secs = UInt16(max(0, min(Double(UInt16.max), elapsedSeconds.rounded())))

        var d = Data()
        d.append(contentsOf: [UInt8(flags & 0xFF), UInt8(flags >> 8)])
        d.append(contentsOf: [UInt8(speed01 & 0xFF), UInt8(speed01 >> 8)])
        d.append(contentsOf: [UInt8(dist & 0xFF), UInt8((dist >> 8) & 0xFF), UInt8((dist >> 16) & 0xFF)])
        d.append(contentsOf: [UInt8(secs & 0xFF), UInt8(secs >> 8)])
        return d
    }

    /// 0x2ACC Fitness Machine Feature (8 octets : 4 Machine + 4 Target Setting).
    private static var featurePayload: Data {
        // Machine Features : Total Distance (bit 2), Elapsed Time (bit 12)
        let machine: UInt32 = (1 << 2) | (1 << 12)
        // Target Setting Features : Speed Target Setting (bit 0)
        let target: UInt32 = (1 << 0)
        var d = Data()
        for shift in stride(from: 0, through: 24, by: 8) { d.append(UInt8((machine >> shift) & 0xFF)) }
        for shift in stride(from: 0, through: 24, by: 8) { d.append(UInt8((target >> shift) & 0xFF)) }
        return d
    }

    /// 0x2AD4 Supported Speed Range (min, max, increment en 0,01 km/h, uint16 LE).
    private static var speedRangePayload: Data {
        let minS = UInt16((Proto.minSpeed * Units.kmPerMile * 100).rounded())
        let maxS = UInt16((Proto.maxSpeed * Units.kmPerMile * 100).rounded())
        let incS = UInt16((0.1 * Units.kmPerMile * 100).rounded())
        var d = Data()
        for v in [minS, maxS, incS] {
            d.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8)])
        }
        return d
    }

    private func publishIfNeeded() {
        guard let pm = peripheral, pm.state == .poweredOn, !serviceAdded else { return }

        let feature = CBMutableCharacteristic(type: featureUUID, properties: [.read],
                                              value: Self.featurePayload, permissions: [.readable])
        let dataCh = CBMutableCharacteristic(type: treadmillDataUUID, properties: [.notify],
                                             value: nil, permissions: [.readable])
        let range = CBMutableCharacteristic(type: speedRangeUUID, properties: [.read],
                                            value: Self.speedRangePayload, permissions: [.readable])
        let ctrl = CBMutableCharacteristic(type: controlPointUUID, properties: [.write, .indicate],
                                           value: nil, permissions: [.writeable])

        let service = CBMutableService(type: ftmsServiceUUID, primary: true)
        service.characteristics = [feature, dataCh, range, ctrl]
        treadmillDataChar = dataCh
        controlPointChar = ctrl
        serviceAdded = true
        pm.add(service)
    }

    private func handleControlPoint(_ data: Data) -> UInt8 {
        let bytes = [UInt8](data)
        guard let op = bytes.first else { return 0x03 } // Invalid Parameter
        switch op {
        case 0x00: // Request Control
            return 0x01
        case 0x01: // Reset
            onStop?()
            return 0x01
        case 0x02: // Set Target Speed (uint16 LE en 0,01 km/h)
            guard bytes.count >= 3 else { return 0x03 }
            let raw = UInt16(bytes[1]) | (UInt16(bytes[2]) << 8)
            let kmh = Double(raw) / 100.0
            let mph = kmh / Units.kmPerMile
            onSetSpeedMph?(mph)
            return 0x01
        case 0x07: // Start or Resume
            onResume?()
            return 0x01
        case 0x08: // Stop or Pause (param: 0x01 = Stop, 0x02 = Pause)
            let param = bytes.count >= 2 ? bytes[1] : 0x01
            if param == 0x02 { onPause?() } else { onStop?() }
            return 0x01
        default:
            return 0x02 // Op Code Not Supported
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension FTMSBridge: CBPeripheralManagerDelegate {
    nonisolated func peripheralManagerDidUpdateState(_ pm: CBPeripheralManager) {
        MainActor.assumeIsolated {
            switch pm.state {
            case .poweredOn:
                publishIfNeeded()
            case .poweredOff:
                statusLabel = "Bluetooth éteint"
            case .unauthorized:
                statusLabel = "Bluetooth non autorisé"
            default:
                statusLabel = "En attente…"
            }
        }
    }

    nonisolated func peripheralManager(_ pm: CBPeripheralManager, didAdd service: CBService,
                                       error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                statusLabel = "Erreur : \(error.localizedDescription)"
                return
            }
            pm.startAdvertising([
                CBAdvertisementDataServiceUUIDsKey: [ftmsServiceUUID],
                CBAdvertisementDataLocalNameKey: "SperaxWalk FTMS",
            ])
        }
    }

    nonisolated func peripheralManagerDidStartAdvertising(_ pm: CBPeripheralManager, error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                statusLabel = "Erreur pub : \(error.localizedDescription)"
            } else {
                statusLabel = "Actif (prêt pour Zwift / Kinomap)"
            }
        }
    }

    nonisolated func peripheralManager(_ pm: CBPeripheralManager, central: CBCentral,
                                       didSubscribeTo characteristic: CBCharacteristic) {
        MainActor.assumeIsolated {
            if characteristic.uuid == treadmillDataUUID {
                subscriberCount += 1
                statusLabel = "Connecté (\(subscriberCount) client\(subscriberCount > 1 ? "s" : ""))"
            }
        }
    }

    nonisolated func peripheralManager(_ pm: CBPeripheralManager, central: CBCentral,
                                       didUnsubscribeFrom characteristic: CBCharacteristic) {
        MainActor.assumeIsolated {
            if characteristic.uuid == treadmillDataUUID {
                subscriberCount = max(0, subscriberCount - 1)
                statusLabel = subscriberCount > 0
                    ? "Connecté (\(subscriberCount) client\(subscriberCount > 1 ? "s" : ""))"
                    : "Actif (prêt pour Zwift / Kinomap)"
            }
        }
    }

    nonisolated func peripheralManager(_ pm: CBPeripheralManager,
                                       didReceiveWrite requests: [CBATTRequest]) {
        MainActor.assumeIsolated {
            for req in requests {
                guard req.characteristic.uuid == controlPointUUID, let val = req.value else {
                    pm.respond(to: req, withResult: .attributeNotFound)
                    continue
                }
                let op = val.first ?? 0
                let result = handleControlPoint(val)
                pm.respond(to: req, withResult: .success)
                if let ctrl = controlPointChar {
                    let response = Data([0x80, op, result])
                    pm.updateValue(response, for: ctrl, onSubscribedCentrals: [req.central])
                }
            }
        }
    }
}

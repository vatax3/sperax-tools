import Foundation
import CoreBluetooth

/// Donnees de diagnostic mises a jour a chaque trame BLE (~4/s).
///
/// Separees de `TreadmillController` pour eviter que `ContentView` ne se
/// redessine 4 fois par seconde : seule la vue Reglages/Diagnostic les observe.
@MainActor
final class TreadmillDiagnostics: ObservableObject {
    @Published var lastFrame: String = ""
    @Published var telemetry: Proto.Telemetry?
    @Published var countersResponse: String?
    @Published var serialNumber: String?

    func reset() {
        telemetry = nil
    }
}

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

    @Published private(set) var state: State = .scanning {
        didSet { if state != oldValue { onStateChange?() } }
    }
    /// Consigne de vitesse, en mph. 0 = arrete. Suit le tapis quand il est
    /// regle autrement (telecommande, boutons du tapis), voir `syncTarget`.
    @Published private(set) var speed: Double = 0
    /// Vitesse **reelle** du tapis, lue dans la telemetrie : 0 des qu'il n'est
    /// pas en marche (pause, decompte, verrou de securite retire...). C'est elle,
    /// et non la consigne, qui decoupe les paliers de la seance.
    @Published private(set) var beltSpeed: Double = 0
    /// Donnees de diagnostic (observees uniquement par l'ecran Reglages).
    let diagnostics = TreadmillDiagnostics()

    var isReady: Bool { state == .ready }

    private let serviceUUID = CBUUID(string: "FFF0")
    private let notifyUUID = CBUUID(string: "FFF1")
    private let writeUUID = CBUUID(string: "FFF2")
    private static let savedPeripheralKey = "tapis.peripheralUUID"

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var reassembler = Reassembler()
    private var heartbeat: Timer?
    private var lastHeartbeat = Date.distantPast
    /// Derniere commande envoyee : la consigne ne se resynchronise sur le tapis
    /// qu'une fois sa rampe ou son decompte passes.
    private var lastCommand = Date.distantPast
    /// Derniere vitesse de marche, pour reprendre apres une pause.
    private var lastMovingSpeed = Proto.minSpeed

    /// Appele a chaque changement de la vitesse **reelle** du tapis, pour
    /// l'enregistreur de seance.
    var onSpeedChange: ((Double) -> Void)?
    /// Appele a chaque changement d'etat de la liaison.
    var onStateChange: (() -> Void)?
    /// Appele a chaque trame de telemetrie valide (~4 fois par seconde).
    var onTelemetry: ((Proto.Telemetry) -> Void)?
    /// Appele quand une commande de vitesse > 0 est envoyee depuis l'app.
    var onCommandSpeed: ((Double) -> Void)?

    override init() {
        super.init()
        // L'identifiant de restauration permet a iOS de relancer l'app en
        // arriere-plan quand le tapis emet, meme apres l'avoir tuee.
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey:
                                                "com.valentin.SperaxWalk.central"])
    }

    // MARK: Commandes

    func setSpeed(_ mph: Double) {
        let clamped = min(max(mph, Proto.minSpeed), Proto.maxSpeed)
        guard isReady else { return }
        send(Proto.speed(clamped))
        speed = clamped
        lastMovingSpeed = clamped
        lastCommand = Date()
        onCommandSpeed?(clamped)
    }

    /// +/- 0,1 mph ; depuis l'arret, repart a la vitesse minimale.
    func nudge(_ delta: Double) {
        let base = speed == 0 ? Proto.minSpeed - delta : speed
        setSpeed(base + delta)
    }

    /// Reprend a la derniere vitesse de marche.
    func resume() { setSpeed(lastMovingSpeed) }

    func togglePause() { speed > 0 ? pause() : resume() }

    /// Arret complet : le tapis remet ses propres compteurs a zero.
    /// `WorkoutRecorder` cumule les pas par-dessus ces remises a zero.
    func stop() {
        guard isReady else { return }
        send(Proto.stop)
        speed = 0
        lastCommand = Date()
    }

    /// Pause : le tapis conserve ses compteurs.
    func pause() {
        guard isReady else { return }
        send(Proto.pause)
        speed = 0
        lastCommand = Date()
    }

    /// Regle l'unite d'affichage physique du tapis (0x0013).
    func setDisplayUnit(imperial: Bool) {
        guard isReady else { return }
        send(Proto.setUnit(imperial: imperial))
    }

    /// Commande vibration (0x0016, 0 = arret).
    func setVibration(_ level: UInt8) {
        guard isReady else { return }
        send(Proto.setVibration(level))
    }

    /// Interroge les compteurs totaux (0x001A) et le numero de serie (0x001D).
    func queryDeviceInfo() {
        guard isReady else { return }
        send(Proto.readCounters)
        send(Proto.readSerial)
    }

    func reconnect() {
        guard central.state == .poweredOn else { return }
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        state = .scanning
        central.scanForPeripherals(withServices: nil)
    }

    /// Reconnecte directement le tapis deja connu via son UUID (plus rapide et
    /// compatible arriere-plan), sinon scanne.
    private func connectSavedOrScan() {
        if let raw = UserDefaults.standard.string(forKey: Self.savedPeripheralKey),
           let uuid = UUID(uuidString: raw),
           let saved = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripheral = saved
            saved.delegate = self
            state = .connecting
            central.connect(saved)
            return
        }
        state = .scanning
        central.scanForPeripherals(withServices: nil)
    }

    private func send(_ data: Data) {
        guard let p = peripheral, let w = writeChar else { return }
        p.writeValue(data, for: w, type: .withoutResponse)
    }

    /// Le heartbeat s'auto-entretient : chaque trame de telemetrie recue en
    /// declenche le suivant. C'est ce qui le fait survivre a l'arriere-plan, ou
    /// aucun `Timer` ne se declenche — l'app n'y reprend la main que sur
    /// evenement BLE. Le `Timer` ne sert plus qu'a amorcer la boucle et a la
    /// relancer si une trame se perd.
    private func sendHeartbeat() {
        guard Date().timeIntervalSince(lastHeartbeat) >= 0.2 else { return }
        lastHeartbeat = Date()
        send(Proto.heartbeat)
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        sendHeartbeat()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendHeartbeat() }
        }
        RunLoop.main.add(t, forMode: .common)   // continue pendant le scroll de l'UI
        heartbeat = t
    }

    private func teardown(_ reason: String?) {
        heartbeat?.invalidate()
        heartbeat = nil
        writeChar = nil
        reassembler = Reassembler()
        diagnostics.reset()
        speed = 0
        if beltSpeed != 0 { beltSpeed = 0; onSpeedChange?(0) }
        state = .disconnected(reason)
    }

    /// Une seance ne doit compter que ce que le tapis fait reellement : s'il est
    /// arrete par sa telecommande, ses boutons ou le verrou de securite, la
    /// consigne envoyee par l'app ne vaut plus rien.
    private func handle(_ t: Proto.Telemetry) {
        let moving = t.state == .running || t.state == .reverse
                  || (t.state == nil && t.mph > 0)      // etat inconnu : on se fie a la vitesse
        let belt = moving ? t.mph : 0
        if belt != beltSpeed {
            beltSpeed = belt
            onSpeedChange?(belt)
        }
        syncTarget(t, belt: belt)
    }

    /// Reporte sur la consigne un reglage fait hors de l'app, mais seulement en
    /// etat stable : pendant un decompte ou une rampe, le tapis n'a pas encore
    /// rejoint la commande qu'on vient d'envoyer.
    private func syncTarget(_ t: Proto.Telemetry, belt: Double) {
        let settled: Set<Proto.State> = [.running, .stopped, .paused, .pausedClearing,
                                         .sleep, .unlocked, .error]
        guard let st = t.state, settled.contains(st),
              Date().timeIntervalSince(lastCommand) > 5,
              belt != speed else { return }
        speed = belt
        if belt > 0 { lastMovingSpeed = belt }
    }
}

// MARK: - CBCentralManagerDelegate

extension TreadmillController: CBCentralManagerDelegate {

    /// iOS relance l'app en arriere-plan sur evenement BLE et lui rend le
    /// peripherique deja connecte : on le reprend au lieu de rescanner.
    nonisolated func centralManager(_ c: CBCentralManager,
                                    willRestoreState dict: [String: Any]) {
        MainActor.assumeIsolated {
            guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
                    as? [CBPeripheral], let p = restored.first else { return }
            peripheral = p
            p.delegate = self
            state = p.state == .connected ? .connecting : .scanning
        }
    }

    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            switch c.state {
            case .poweredOn:
                // Liaison restauree : reprendre la decouverte GATT plutot que rescanner.
                if let p = peripheral, p.state == .connected {
                    state = .connecting
                    p.discoverServices([serviceUUID])
                    return
                }
                connectSavedOrScan()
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
            UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.savedPeripheralKey)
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
            // Reconnexion directe sur le peripherique deja connu (fonctionne
            // aussi en arriere-plan, contrairement a un scan sans service UUID).
            p.delegate = self
            peripheral = p
            state = .connecting
            c.connect(p)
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
                diagnostics.lastFrame = hex(f)
                guard let m = Proto.parse(f), m.crcValid else { continue }
                if let t = Proto.telemetry(m) {
                    diagnostics.telemetry = t
                    handle(t)
                    onTelemetry?(t)
                    sendHeartbeat()   // entretient la boucle, y compris en arriere-plan
                } else if m.cmd == Proto.countersCmd {
                    diagnostics.countersResponse = hex(m.payload)
                } else if m.cmd == Proto.serialCmd {
                    let ascii = String(bytes: m.payload, encoding: .utf8)?
                        .trimmingCharacters(in: .controlCharacters.union(.whitespaces))
                    diagnostics.serialNumber = (ascii?.isEmpty == false) ? ascii : hex(m.payload)
                }
            }
        }
    }
}

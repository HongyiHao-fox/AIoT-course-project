import Combine
import CoreBluetooth
import Foundation

struct NearbyDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int

    var signal: String {
        rssi > -60 ? "Strong" : (rssi > -75 ? "Medium" : "Weak")
    }
}

final class BLEManager: NSObject, ObservableObject {
    @Published private(set) var status = "Starting Bluetooth…"
    @Published private(set) var isReady = false
    @Published private(set) var nearby: [NearbyDevice] = []
    // The ESP32 selected for this iPhone; auto-connect only to this board, not a teammate's.
    @Published private(set) var chosenID: UUID?
    @Published private(set) var chosenName: String?
    // One phone per ESP32; after release, do not reconnect so a teammate can connect.
    @Published private(set) var paused = false
    // Whether the ESP32 firmware exposes the speaker characteristic (older firmware does not).
    @Published private(set) var hasSpeaker = false

    // Speech protocol version: hello v2 enables speech_cancel and playback events; older firmware remains at version 1.
    var speechProtocol = 1

    var onTX: ((Data) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onVideo: ((Data) -> Void)?
    var onReadyChange: ((Bool) -> Void)?
    // iOS-provided reason for unexpected disconnects; used only in logs.
    var onDisconnect: ((String) -> Void)?
    // The final packet of a speech clip has been handed to the system for transmission.
    var onClipSent: ((UInt16) -> Void)?
    // Called before sending the final packet; false means this expired clip was stopped.
    var clipMayFinish: ((UInt16) -> Bool)?

    private static let chosenIDKey = "esp32DeviceID"
    private static let chosenNameKey = "esp32DeviceName"

    private let serviceID = CBUUID(string: NavAidBLE.serviceUUID)
    private let txID = CBUUID(string: NavAidBLE.txUUID)
    private let audioID = CBUUID(string: NavAidBLE.audioUUID)
    private let videoID = CBUUID(string: NavAidBLE.videoUUID)
    private let rxID = CBUUID(string: NavAidBLE.rxUUID)
    private let speakerID = CBUUID(string: NavAidBLE.speakerUUID)

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var speaker: CBCharacteristic?
    private var outbox = SpeakerOutbox()
    // Number of acknowledged RX writes sent and confirmed; wait for speech_cancel confirmation before sending after a cutoff.
    private var rxIssued = 0
    private var rxAcked = 0
    private var audioHoldUntil: Int?
    private var seen: [UUID: CBPeripheral] = [:]
    private var browsing = false
    // If the original peripheral ID is not found after this interval, identify the board by name.
    private var lostSince: Date?
    private var retryTimer: Timer?

    private static let retrySeconds: TimeInterval = 10
    private static let sameNameAfterSeconds: TimeInterval = 6

    override init() {
        let defaults = UserDefaults.standard
        chosenID = defaults.string(forKey: Self.chosenIDKey).flatMap(UUID.init(uuidString:))
        chosenName = defaults.string(forKey: Self.chosenNameKey)
        super.init()
        // State restoration lets iOS wake the app for Bluetooth events and restore connections after termination.
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "NavAidCentral"]
        )
        // iOS can stall a reconnect request; retry every 10 seconds while disconnected (the timer pauses in the background).
        retryTimer = Timer.scheduledTimer(withTimeInterval: Self.retrySeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryIfStuck() }
        }
    }

    func send(_ line: Data) {
        guard let peripheral, let rx, isReady else { return }
        let maxChunk = max(20, peripheral.maximumWriteValueLength(for: .withResponse))
        var offset = 0
        while offset < line.count {
            let end = min(offset + maxChunk, line.count)
            peripheral.writeValue(line.subdata(in: offset..<end), for: rx, type: .withResponse)
            rxIssued += 1
            offset = end
        }
    }

    // Speech uses write-without-response; wait for peripheralIsReady when the iOS buffer is full.
    // Check clipMayFinish before the final packet so an expired, incomplete clip is not played by the ESP32.
    private func pumpSpeaker() {
        guard let peripheral, let speaker else {
            outbox.removeAll()
            return
        }
        while audioHoldUntil == nil, peripheral.canSendWriteWithoutResponse, let upcoming = outbox.upcoming {
            if upcoming.last, clipMayFinish?(upcoming.id) == false, outbox.upcoming?.id != upcoming.id { continue }
            guard let next = outbox.next() else { break }
            peripheral.writeValue(next.chunk, for: speaker, type: .withoutResponse)
            if next.last { onClipSent?(next.id) }
        }
    }

    func reconnect() {
        paused = false
        disconnect()
        startScan()
    }

    func release() {
        paused = true
        lostSince = nil
        disconnect()
        if !browsing {
            central.stopScan()
        }
        status = "Disconnected. The ESP32 is free for a teammate to use"
    }

    func resume() {
        paused = false
        startScan()
    }

    func choose(_ device: NearbyDevice) {
        paused = false
        chosenID = device.id
        chosenName = device.name
        UserDefaults.standard.set(device.id.uuidString, forKey: Self.chosenIDKey)
        UserDefaults.standard.set(device.name, forKey: Self.chosenNameKey)
        if peripheral?.identifier != device.id {
            disconnect()
        }
        if let target = seen[device.id] {
            connect(target)
        } else {
            startScan()
        }
    }

    func forget() {
        chosenID = nil
        chosenName = nil
        UserDefaults.standard.removeObject(forKey: Self.chosenIDKey)
        UserDefaults.standard.removeObject(forKey: Self.chosenNameKey)
        disconnect()
        startScan()
    }

    // Scan continuously while the device picker is open to update nearby devices and signal strength.
    func startBrowsing() {
        browsing = true
        nearby.removeAll()
        scan()
    }

    func stopBrowsing() {
        browsing = false
        if isReady || paused {
            central.stopScan()
        } else {
            scan()
        }
    }

    private func disconnect() {
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        setReady(false)
    }

    private func startScan() {
        guard central.state == .poweredOn, !paused else { return }
        lostSince = lostSince ?? Date()
        if let chosenID {
            // The system may already be connected (for example after app restoration); connect by ID without scanning.
            if let known = central.retrieveConnectedPeripherals(withServices: [serviceID])
                .first(where: { $0.identifier == chosenID })
                ?? central.retrievePeripherals(withIdentifiers: [chosenID]).first {
                connect(known)
            }
            status = "Looking for \(chosenName ?? NavAidBLE.deviceName)… (if a teammate's phone is connected to it, wait for them to tap Disconnect)"
        } else {
            status = "Searching for ESP32…"
        }
        // Scan concurrently so the board can still be identified by name if its original ID is unavailable.
        scan()
    }

    private func retryIfStuck() {
        guard !paused, !isReady, central.state == .poweredOn else { return }
        // Do not interrupt a connection that is already discovering services.
        if let peripheral, peripheral.state == .connected { return }
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        startScan()
    }

    private func scan() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(
            withServices: [serviceID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: browsing]
        )
    }

    private func connect(_ target: CBPeripheral) {
        peripheral = target
        target.delegate = self
        status = "Connecting to \(chosenName ?? target.name ?? NavAidBLE.deviceName)…"
        central.connect(target, options: nil)
    }

    private func setReady(_ ready: Bool) {
        guard ready != isReady else { return }
        isReady = ready
        if ready {
            lostSince = nil
            if !browsing {
                central.stopScan()
            }
        } else {
            rx = nil
            speaker = nil
            hasSpeaker = false
            outbox.removeAll()
            rxIssued = 0
            rxAcked = 0
            audioHoldUntil = nil
            speechProtocol = 1
        }
        onReadyChange?(ready)
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if let peripheral, peripheral.state == .connected {
                peripheral.discoverServices([serviceID])
            } else if let peripheral {
                connect(peripheral)
                scan()
            } else {
                startScan()
            }
        case .poweredOff:
            setReady(false)
            status = "Bluetooth is off. Turn it on in Settings"
        case .unauthorized:
            status = "Bluetooth permission denied: Settings > Privacy & Security > Bluetooth"
        case .unsupported:
            status = "This device doesn't support Bluetooth (the simulator doesn't either)"
        default:
            status = "Bluetooth state unknown"
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            peripheral = restored
            restored.delegate = self
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier
        seen[id] = peripheral
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name ?? NavAidBLE.deviceName
        let rssi = RSSI.intValue
        if rssi < 0 && rssi > -127 {
            if let index = nearby.firstIndex(where: { $0.id == id }) {
                nearby[index].name = name
                nearby[index].rssi = rssi
            } else {
                nearby.append(NearbyDevice(id: id, name: name, rssi: rssi))
            }
        }
        guard !paused, !isReady else { return }
        if let current = self.peripheral, current.state == .connected { return }
        if chosenID == nil {
            // If no board has been selected, automatically choose the first one found.
            choose(NearbyDevice(id: id, name: name, rssi: rssi))
        } else if id == chosenID {
            if let current = self.peripheral, current.identifier == id, current.state == .connecting { return }
            connect(peripheral)
        } else if name == chosenName,
                  let lostSince, Date().timeIntervalSince(lostSince) > Self.sameNameAfterSeconds {
            // If the original ID is missing but a board with the same name is found, its Bluetooth address may have changed.
            choose(NearbyDevice(id: id, name: name, rssi: rssi))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "Connected, getting ready…"
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        status = "Connection failed, searching again…"
        self.peripheral = nil
        startScan()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        // We initiated the disconnect (switching or forgetting a device), so do not reconnect.
        guard !paused, peripheral.identifier == chosenID, self.peripheral?.identifier == peripheral.identifier else { return }
        setReady(false)
        // No error means we cancelled the attempt ourselves (for example, before retrying); do not log it.
        if let error { onDisconnect?(Self.disconnectReason(error)) }
        lostSince = lostSince ?? Date()
        status = "Connection lost, waiting for \(chosenName ?? NavAidBLE.deviceName) to come back…"
        // Leave the connection request open so iOS reconnects when the device returns to range, even in the background.
        central.connect(peripheral, options: nil)
        scan()
    }

    // Timeout usually means the board restarted, lost power, or froze; a remote disconnect may mean firmware main() exited.
    static func disconnectReason(_ error: Error) -> String {
        let code = (error as NSError).code
        switch (error as? CBError)?.code {
        case .connectionTimeout?:
            return "The ESP32 suddenly lost signal, most likely because the board restarted, lost power or froze (CBError \(code))"
        case .peripheralDisconnected?:
            return "The ESP32 disconnected itself, most likely because the firmware crashed and exited (CBError \(code))"
        default:
            return "\(error.localizedDescription) (error code \(code))"
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            status = "The device has no navigation service. Check the ESP32 firmware"
            return
        }
        peripheral.discoverCharacteristics([txID, audioID, videoID, rxID, speakerID], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case txID, audioID, videoID:
                peripheral.setNotifyValue(true, for: characteristic)
            case rxID:
                rx = characteristic
            case speakerID:
                speaker = characteristic
            default:
                break
            }
        }
        if rx == nil {
            status = "The ESP32 is missing the receive characteristic. Check the firmware"
            return
        }
        status = "Connected to \(chosenName ?? peripheral.name ?? NavAidBLE.deviceName)"
        hasSpeaker = speaker != nil
        setReady(true)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpSpeaker()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == rxID else { return }
        rxAcked += 1
        if let target = audioHoldUntil, rxAcked >= target {
            audioHoldUntil = nil
            pumpSpeaker()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        switch characteristic.uuid {
        case txID:
            onTX?(value)
        case audioID:
            onAudio?(value)
        case videoID:
            onVideo?(value)
        default:
            break
        }
    }
}

extension BLEManager: SpeakerLink {
    var speechReady: Bool { isReady && speaker != nil }
    var canAbortClips: Bool { speechProtocol >= 2 }

    func sendClip(id: UInt16, stream: Data) {
        guard let peripheral, speaker != nil, isReady else { return }
        outbox.add(id: id, stream: stream, chunkSize: peripheral.maximumWriteValueLength(for: .withoutResponse))
        pumpSpeaker()
    }

    func abortClip(id: UInt16) -> ClipAbort {
        outbox.abort(id: id)
    }

    func sendSpeechCommand(_ message: [String: Any], holdAudio: Bool) {
        send(DeviceMessage.encode(message))
        if holdAudio, rxAcked < rxIssued { audioHoldUntil = rxIssued }
    }
}

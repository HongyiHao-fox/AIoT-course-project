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
    // 这台 iPhone 选定的 ESP32：只自动连接它，不会连到队友的板子上
    @Published private(set) var chosenID: UUID?
    @Published private(set) var chosenName: String?
    // 一块 ESP32 只能连一台手机：点「断开」后不再自动重连，让队友的手机连
    @Published private(set) var paused = false
    // ESP32 固件有没有扬声器特征（旧固件没有）
    @Published private(set) var hasSpeaker = false

    // 固件的语音协议版本：收到固件的 hello v2 以后是 2（支持 speech_cancel 和播放事件），旧固件一直是 1
    var speechProtocol = 1

    var onTX: ((Data) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onVideo: ((Data) -> Void)?
    var onReadyChange: ((Bool) -> Void)?
    // 意外断开时 iOS 给的原因（中文），只用来写日志
    var onDisconnect: ((String) -> Void)?
    // 一段语音的最后一包已经交给系统发送
    var onClipSent: ((UInt16) -> Void)?
    // 一句的最后一包发出之前问一次；返回 false 表示这一句已经被停发（过期了）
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
    // RX 写入（带确认）发出和确认的个数：停发半句语音后，等 speech_cancel 被确认再发下一句
    private var rxIssued = 0
    private var rxAcked = 0
    private var audioHoldUntil: Int?
    private var seen: [UUID: CBPeripheral] = [:]
    private var browsing = false
    // 从什么时候开始没连上：超过一段时间还找不到原来的编号，就按名字认板子
    private var lostSince: Date?
    private var retryTimer: Timer?

    private static let retrySeconds: TimeInterval = 10
    private static let sameNameAfterSeconds: TimeInterval = 6

    override init() {
        let defaults = UserDefaults.standard
        chosenID = defaults.string(forKey: Self.chosenIDKey).flatMap(UUID.init(uuidString:))
        chosenName = defaults.string(forKey: Self.chosenNameKey)
        super.init()
        // 恢复标识：App 在后台被系统关掉后，蓝牙有动静时系统会把 App 叫醒并恢复连接
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "NavAidCentral"]
        )
        // iOS 的"等设备回来"请求偶尔会卡住：没连上时每 10 秒重新发起一次（App 在后台时计时器不运行）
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

    // 语音用 write without response 发送：iOS 缓冲满了就等 peripheralIsReady 再接着发。
    // 最后一包之前先问 clipMayFinish：过期的句子在这里被截断，ESP32 收不全就不会播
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

    // 打开"选择设备"页面时一直扫描，实时更新附近设备和信号强弱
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
            // 系统里可能已经连着（例如 App 刚被系统恢复）；也可以不扫描直接按编号连接
            if let known = central.retrieveConnectedPeripherals(withServices: [serviceID])
                .first(where: { $0.identifier == chosenID })
                ?? central.retrievePeripherals(withIdentifiers: [chosenID]).first {
                connect(known)
            }
            status = "Looking for \(chosenName ?? NavAidBLE.deviceName)… (if a teammate's phone is connected to it, wait for them to tap Disconnect)"
        } else {
            status = "Searching for ESP32…"
        }
        // 同时扫描：找不到原来的编号时，还能按名字认出板子
        scan()
    }

    private func retryIfStuck() {
        guard !paused, !isReady, central.state == .poweredOn else { return }
        // 已经连上、正在读取服务，不要打断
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
            // 还没选过：自动用第一块找到的（只有一块 ESP32 时不用手动选）
            choose(NearbyDevice(id: id, name: name, rssi: rssi))
        } else if id == chosenID {
            if let current = self.peripheral, current.identifier == id, current.state == .connecting { return }
            connect(peripheral)
        } else if name == chosenName,
                  let lostSince, Date().timeIntervalSince(lostSince) > Self.sameNameAfterSeconds {
            // 一直找不到原来的编号，但有同名的板子：多半是同一块板子的蓝牙地址变了（例如重刷了固件）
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
        // 是我们自己断开的（换了设备 / 忘记设备），不用重连
        guard !paused, peripheral.identifier == chosenID, self.peripheral?.identifier == peripheral.identifier else { return }
        setReady(false)
        // 没有错误是我们自己取消的（例如重试时取消还没连上的连接），不记
        if let error { onDisconnect?(Self.disconnectReason(error)) }
        lostSince = lostSince ?? Date()
        status = "Connection lost, waiting for \(chosenName ?? NavAidBLE.deviceName) to come back…"
        // 不设超时的连接请求：设备回到范围内时 iOS 会自动连上（App 在后台也可以）
        central.connect(peripheral, options: nil)
        scan()
    }

    // 超时：板子突然没了信号，多半是重启、掉电或卡死。对方断开：板子自己关了连接，多半是固件 main() 出错退出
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

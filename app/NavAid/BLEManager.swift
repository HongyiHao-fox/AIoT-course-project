import Combine
import CoreBluetooth
import Foundation

struct NearbyDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int

    var signal: String {
        rssi > -60 ? "强" : (rssi > -75 ? "中" : "弱")
    }
}

final class BLEManager: NSObject, ObservableObject {
    @Published private(set) var status = "正在启动蓝牙…"
    @Published private(set) var isReady = false
    @Published private(set) var nearby: [NearbyDevice] = []
    // 这台 iPhone 选定的 ESP32：只自动连接它，不会连到队友的板子上
    @Published private(set) var chosenID: UUID?
    @Published private(set) var chosenName: String?
    // 一块 ESP32 只能连一台手机：点「断开」后不再自动重连，让队友的手机连
    @Published private(set) var paused = false
    // ESP32 固件有没有扬声器特征（旧固件没有）
    @Published private(set) var hasSpeaker = false

    var onTX: ((Data) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onVideo: ((Data) -> Void)?
    var onReadyChange: ((Bool) -> Void)?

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
    private var speakerQueue: [Data] = []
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
            offset = end
        }
    }

    // 语音用 write without response 发送：iOS 缓冲满了就等 peripheralIsReady 再接着发
    func sendSpeaker(_ stream: Data) {
        guard let peripheral, speaker != nil, isReady else { return }
        speakerQueue += SpeakerStream.chunks(stream, size: peripheral.maximumWriteValueLength(for: .withoutResponse))
        pumpSpeaker()
    }

    private func pumpSpeaker() {
        guard let peripheral, let speaker else {
            speakerQueue.removeAll()
            return
        }
        while !speakerQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(speakerQueue.removeFirst(), for: speaker, type: .withoutResponse)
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
        status = "已断开，ESP32 可以给队友用了"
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
            status = "正在找 \(chosenName ?? NavAidBLE.deviceName)…（如果队友的手机连着它，要等对方点「断开」）"
        } else {
            status = "正在搜索 ESP32…"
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
        status = "正在连接 \(chosenName ?? target.name ?? NavAidBLE.deviceName)…"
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
            speakerQueue.removeAll()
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
            status = "蓝牙已关闭，请在设置里打开"
        case .unauthorized:
            status = "没有蓝牙权限：设置 > 隐私与安全性 > 蓝牙"
        case .unsupported:
            status = "这台设备不支持蓝牙（模拟器不支持）"
        default:
            status = "蓝牙状态未知"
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
        status = "已连接，正在准备…"
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        status = "连接失败，重新搜索…"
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
        lostSince = lostSince ?? Date()
        status = "连接断开，等待 \(chosenName ?? NavAidBLE.deviceName) 回来…"
        // 不设超时的连接请求：设备回到范围内时 iOS 会自动连上（App 在后台也可以）
        central.connect(peripheral, options: nil)
        scan()
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            status = "设备上没有导航服务，请检查 ESP32 固件"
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
            status = "ESP32 缺少接收特征，请检查固件"
            return
        }
        status = "已连接 \(chosenName ?? peripheral.name ?? NavAidBLE.deviceName)"
        hasSpeaker = speaker != nil
        setReady(true)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpSpeaker()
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

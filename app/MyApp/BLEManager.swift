import Combine
import CoreBluetooth
import Foundation

final class BLEManager: NSObject, ObservableObject {
    @Published private(set) var status = "正在启动蓝牙…"
    @Published private(set) var isReady = false

    /// 收到 ESP32 的 JSON 数据块（可能只是半条消息，由 Bridge 拼成整行）
    var onTX: ((Data) -> Void)?
    /// 收到一块录音数据（PCM）
    var onAudio: ((Data) -> Void)?
    /// 收到一块图片数据（JPEG）
    var onImage: ((Data) -> Void)?
    /// 连接状态变化（true = 可以收发数据）
    var onReadyChange: ((Bool) -> Void)?

    private let serviceID = CBUUID(string: NavAidBLE.serviceUUID)
    private let txID = CBUUID(string: NavAidBLE.txUUID)
    private let audioID = CBUUID(string: NavAidBLE.audioUUID)
    private let imageID = CBUUID(string: NavAidBLE.imageUUID)
    private let rxID = CBUUID(string: NavAidBLE.rxUUID)

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?

    override init() {
        super.init()
        // 恢复标识：App 在后台被系统关掉后，蓝牙有动静时系统会把 App 叫醒并恢复连接
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "NavAidCentral"]
        )
    }

    /// 发一行 JSON 给 ESP32（太长会自动拆成几块）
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

    /// 断开并重新搜索
    func reconnect() {
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        setReady(false)
        startScan()
    }

    private func startScan() {
        guard central.state == .poweredOn else { return }
        // 系统里可能已经连着（例如 App 刚被系统恢复）
        if let known = central.retrieveConnectedPeripherals(withServices: [serviceID]).first {
            connect(known)
            return
        }
        status = "正在搜索 \(NavAidBLE.deviceName)…"
        central.scanForPeripherals(withServices: [serviceID], options: nil)
    }

    private func connect(_ target: CBPeripheral) {
        central.stopScan()
        peripheral = target
        target.delegate = self
        status = "正在连接 \(target.name ?? NavAidBLE.deviceName)…"
        central.connect(target, options: nil)
    }

    private func setReady(_ ready: Bool) {
        guard ready != isReady else { return }
        isReady = ready
        if !ready { rx = nil }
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
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = "已连接，正在准备…"
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        status = "连接失败，重新搜索…"
        self.peripheral = nil
        startScan()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        setReady(false)
        status = "连接断开，等待 \(NavAidBLE.deviceName) 回来…"
        // 不设超时的连接请求：设备回到范围内时 iOS 会自动连上（App 在后台也可以）
        central.connect(peripheral, options: nil)
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            status = "设备上没有导航服务，请检查 ESP32 固件"
            return
        }
        peripheral.discoverCharacteristics([txID, audioID, imageID, rxID], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case txID, audioID, imageID:
                peripheral.setNotifyValue(true, for: characteristic)
            case rxID:
                rx = characteristic
            default:
                break
            }
        }
        if rx == nil {
            status = "ESP32 缺少接收特征，请检查固件"
            return
        }
        status = "已连接 \(peripheral.name ?? NavAidBLE.deviceName)"
        setReady(true)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        switch characteristic.uuid {
        case txID:
            onTX?(value)
        case audioID:
            onAudio?(value)
        case imageID:
            onImage?(value)
        default:
            break
        }
    }
}

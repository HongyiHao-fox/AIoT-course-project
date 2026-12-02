import Combine
import CoreLocation
import Foundation

final class LocationProvider: NSObject, ObservableObject {
    #if targetEnvironment(simulator)
    static let isSimulator = true
    #else
    static let isSimulator = false
    #endif

    /// 精度比这个差（米）的定位不用：纽约高楼之间 GPS 可能漂几十米
    static let maxAccuracyM: CLLocationAccuracy = 65
    /// 比这个旧（秒）的定位不用：刚开始定位时系统可能先给一个缓存的旧位置
    static let maxAgeS: TimeInterval = 10

    @Published private(set) var status = "未开始"

    /// 收到一个可以用的新位置
    var onLocation: ((CLLocation) -> Void)?

    /// 是否接受模拟出来的位置（模拟器、Xcode 模拟定位）：默认不接受，只有进入测试模式才接受
    var allowSimulated = false {
        didSet {
            guard wanted, oldValue != allowSimulated else { return }
            if Self.isSimulator {
                status = allowSimulated ? "等待模拟器位置（Features > Location）…" : Self.realModeOnSimulator
            }
            // 重新开始定位，马上拿一个新位置（位置不动时系统不会自己再发）
            manager.stopUpdatingLocation()
            manager.startUpdatingLocation()
        }
    }

    private static let realModeOnSimulator = "真实模式：模拟器没有真实 GPS，请在 iPhone 上使用"

    /// 这个位置是不是模拟出来的
    static func isSimulated(_ location: CLLocation) -> Bool {
        isSimulator || location.sourceInformation?.isSimulatedBySoftware == true
    }

    private let manager = CLLocationManager()
    private var wanted = false
    private var askedForPrecise = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .otherNavigation  // 步行导航
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        wanted = true
        switch manager.authorizationStatus {
        case .notDetermined:
            status = "等待定位权限…"
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            status = "没有定位权限：设置 > 隐私与安全性 > 定位服务"
        default:
            begin()
        }
    }

    func stop() {
        wanted = false
        manager.stopUpdatingLocation()
        status = "已停止（使用 ESP32 的 GPS）"
    }

    private func begin() {
        // 锁屏、App 在后台时继续定位（需要 Info.plist 的 UIBackgroundModes 里有 location）
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        if Self.isSimulator {
            status = allowSimulated ? "等待模拟器位置（Features > Location）…" : Self.realModeOnSimulator
        } else {
            status = "正在定位…"
        }
        askForPreciseLocationIfNeeded()
    }

    /// 用户关掉了"精确位置"时误差有几公里，没法导航：请求临时打开（每次启动只问一次）
    private func askForPreciseLocationIfNeeded() {
        guard manager.accuracyAuthorization == .reducedAccuracy, !askedForPrecise else { return }
        askedForPrecise = true
        manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "Navigation")
    }
}

extension LocationProvider: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wanted else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            begin()
        case .denied, .restricted:
            status = "没有定位权限：设置 > 隐私与安全性 > 定位服务"
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 精度小于 0 表示这次定位无效
        guard let location = locations.last, location.horizontalAccuracy >= 0 else { return }
        let accuracy = location.horizontalAccuracy

        if manager.accuracyAuthorization == .reducedAccuracy {
            status = "“精确位置”已关闭：设置 > 隐私与安全性 > 定位服务 > NavAid > 精确位置"
            return
        }
        let simulated = Self.isSimulated(location)
        if simulated && !allowSimulated {
            status = Self.isSimulator
                ? Self.realModeOnSimulator
                : "位置是 Xcode 模拟的，真实模式不用。Xcode 底部定位按钮选 Don't Simulate Location"
            return
        }
        if -location.timestamp.timeIntervalSinceNow > Self.maxAgeS {
            return  // 缓存的旧位置
        }
        if !simulated && accuracy > Self.maxAccuracyM {
            status = String(format: "GPS 信号弱（±%.0f 米），等待更准的位置…", accuracy)
            return
        }

        let source = Self.isSimulator ? "模拟器位置" : (simulated ? "Xcode 模拟位置" : "GPS")
        status = String(format: "%@ ±%.0f 米", source, accuracy)
        onLocation?(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .locationUnknown {
            // 暂时没有位置，系统会继续尝试，不算失败
            status = Self.isSimulator
                ? "还没有位置（模拟器：Features > Location 设置位置）"
                : "还没有 GPS 信号，请到室外或窗边"
        } else {
            status = "定位失败：\(error.localizedDescription)"
        }
    }
}

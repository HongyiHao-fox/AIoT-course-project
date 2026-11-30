import Combine
import CoreLocation
import Foundation

/// iPhone 的定位，和 Apple 地图导航一样：锁屏后也继续定位。
/// - 真 iPhone：只用真实 GPS（Xcode 模拟出来的位置不用）
/// - 模拟器：模拟器没有 GPS，用模拟器的位置（Features > Location，或 app/simulate_walk.sh）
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
        status = Self.isSimulator ? "等待模拟器位置（Features > Location）…" : "正在定位…"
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
            status = "“精确位置”已关闭：设置 > 隐私与安全性 > 定位服务 > MyApp > 精确位置"
            return
        }
        if -location.timestamp.timeIntervalSinceNow > Self.maxAgeS {
            return  // 缓存的旧位置
        }
        if !Self.isSimulator {
            if location.sourceInformation?.isSimulatedBySoftware == true {
                // 在 Xcode 底部的定位按钮里选了模拟位置：真 iPhone 上不用
                status = "位置是 Xcode 模拟的，已忽略。Xcode 底部定位按钮选 Don't Simulate Location"
                return
            }
            if accuracy > Self.maxAccuracyM {
                status = String(format: "GPS 信号弱（±%.0f 米），等待更准的位置…", accuracy)
                return
            }
        }

        status = String(format: "%@ ±%.0f 米", Self.isSimulator ? "模拟器位置" : "GPS", accuracy)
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

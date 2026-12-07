import Combine
import CoreLocation
import Foundation

final class LocationProvider: NSObject, ObservableObject {
    #if targetEnvironment(simulator)
    static let isSimulator = true
    #else
    static let isSimulator = false
    #endif

    @Published private(set) var status = "Not started"

    /// 收到一个可以用的新位置
    var onLocation: ((CLLocation) -> Void)?

    /// 是否接受模拟出来的位置（模拟器、Xcode 模拟定位）：默认不接受，只有进入测试模式才接受
    var allowSimulated = false {
        didSet {
            guard wanted, oldValue != allowSimulated else { return }
            if Self.isSimulator {
                status = allowSimulated ? "Waiting for simulator location (Features > Location)…" : Self.realModeOnSimulator
            }
            // 重新开始定位，马上拿一个新位置（位置不动时系统不会自己再发）
            manager.stopUpdatingLocation()
            manager.startUpdatingLocation()
        }
    }

    private static let realModeOnSimulator = "Real Mode: the simulator has no real GPS. Use an iPhone"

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
            status = "Waiting for location permission…"
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            status = "Location permission denied: Settings > Privacy & Security > Location Services"
        default:
            begin()
        }
    }

    func stop() {
        wanted = false
        manager.stopUpdatingLocation()
        status = "Stopped (using the ESP32's GPS)"
    }

    private func begin() {
        // 锁屏、App 在后台时继续定位（需要 Info.plist 的 UIBackgroundModes 里有 location）
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        if Self.isSimulator {
            status = allowSimulated ? "Waiting for simulator location (Features > Location)…" : Self.realModeOnSimulator
        } else {
            status = "Locating…"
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
            status = "Location permission denied: Settings > Privacy & Security > Location Services"
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let accuracy = location.horizontalAccuracy

        if manager.accuracyAuthorization == .reducedAccuracy {
            status = "Precise Location is off: Settings > Privacy & Security > Location Services > NavAid > Precise Location"
            return
        }
        let simulated = Self.isSimulated(location)
        switch FixFilter.check(
            lat: location.coordinate.latitude, lng: location.coordinate.longitude,
            accuracy: accuracy, age: -location.timestamp.timeIntervalSinceNow,
            simulated: simulated, allowSimulated: allowSimulated
        ) {
        case .ok:
            break
        case .invalid, .stale:
            return  // 无效（精度小于 0）或缓存的旧位置
        case .simulated:
            status = Self.isSimulator
                ? Self.realModeOnSimulator
                : "The location is simulated by Xcode, which Real Mode doesn't accept. In Xcode's bottom location button, choose Don't Simulate Location"
            return
        case .inaccurate:
            status = String(format: "Weak GPS signal (±%.0f m), waiting for a more accurate location…", accuracy)
            return
        }

        let source = Self.isSimulator ? "Simulator location" : (simulated ? "Xcode simulated location" : "GPS")
        status = String(format: "%@ ±%.0f m", source, accuracy)
        onLocation?(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .locationUnknown {
            // 暂时没有位置，系统会继续尝试，不算失败
            status = Self.isSimulator
                ? "No location yet (simulator: set one in Features > Location)"
                : "No GPS signal yet. Go outdoors or next to a window"
        } else {
            status = "Location failed: \(error.localizedDescription)"
        }
    }
}

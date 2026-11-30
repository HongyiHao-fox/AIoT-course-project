import Combine
import CoreLocation
import Foundation

/// iPhone 自己的 GPS，和 Apple 地图导航一样：锁屏后也继续定位
final class LocationProvider: NSObject, ObservableObject {
    @Published private(set) var status = "未开始"

    /// 收到新位置
    var onLocation: ((CLLocation) -> Void)?

    private let manager = CLLocationManager()
    private var wanted = false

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
        status = "正在定位…"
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
        status = String(format: "定位中（精度 ±%.0f 米）", location.horizontalAccuracy)
        onLocation?(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .locationUnknown {
            // 暂时没有位置，系统会继续尝试，不算失败。
            // 模拟器没有 GPS，也不会用电脑的位置：要在 Features > Location 里设置。
            status = "还没有位置（模拟器：Features > Location 设置位置）"
        } else {
            status = "定位失败：\(error.localizedDescription)"
        }
    }
}

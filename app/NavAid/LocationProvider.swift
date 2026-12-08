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

    /// Called when a usable new location is received.
    var onLocation: ((CLLocation) -> Void)?

    /// Whether simulated locations (simulator or Xcode) are accepted; enabled only in Test Mode.
    var allowSimulated = false {
        didSet {
            guard wanted, oldValue != allowSimulated else { return }
            if Self.isSimulator {
                status = allowSimulated ? "Waiting for simulator location (Features > Location)…" : Self.realModeOnSimulator
            }
            // Restart location updates to request a fresh fix even when the device has not moved.
            manager.stopUpdatingLocation()
            manager.startUpdatingLocation()
        }
    }

    private static let realModeOnSimulator = "Real Mode: the simulator has no real GPS. Use an iPhone"

    /// Whether this location is simulated.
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
        manager.activityType = .otherNavigation  // Walking navigation.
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

    private func begin() {
        // Continue location updates while locked or in the background; requires the location background mode in Info.plist.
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

    /// Request temporary precise location when reduced accuracy would make navigation unusable; ask once per launch.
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
            return  // Invalid (negative accuracy) or cached location.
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
            // The system will keep trying when no location is temporarily available; this is not a failure.
            status = Self.isSimulator
                ? "No location yet (simulator: set one in Features > Location)"
                : "No GPS signal yet. Go outdoors or next to a window"
        } else {
            status = "Location failed: \(error.localizedDescription)"
        }
    }
}

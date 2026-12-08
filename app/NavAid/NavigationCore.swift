import Foundation

struct LatLng: Equatable {
    var lat: Double
    var lng: Double
}

enum Geo {
    static let earthRadiusM = 6371000.0

    static func haversineM(_ a: LatLng, _ b: LatLng) -> Double {
        let lat1 = a.lat * .pi / 180, lat2 = b.lat * .pi / 180
        let dLat = lat2 - lat1, dLng = (b.lng - a.lng) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * earthRadiusM * asin(min(1, sqrt(h)))
    }

    // Decode a Google encoded polyline into coordinates.
    static func decodePolyline(_ encoded: String) -> [LatLng] {
        let bytes = Array(encoded.utf8)
        var points: [LatLng] = []
        var index = 0, lat = 0, lng = 0
        while index < bytes.count {
            for isLng in [false, true] {
                var shift = 0, result = 0
                while index < bytes.count {
                    let byte = Int(bytes[index]) - 63
                    index += 1
                    result |= (byte & 0x1F) << shift
                    shift += 5
                    if byte < 0x20 { break }
                }
                let delta = result & 1 != 0 ? ~(result >> 1) : result >> 1
                if isLng { lng += delta } else { lat += delta }
            }
            points.append(LatLng(lat: Double(lat) / 1e5, lng: Double(lng) / 1e5))
        }
        return points
    }

    static func extractDestination(_ text: String) -> String {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var destination = original
        while let last = destination.last, "。？！？，,.!? ".contains(last) { destination.removeLast() }
        let chinese = #"^(?:请问|请)?(?:带我去|带我到|导航到|导航去|我要去|我想去|去)\s*"#
        let english = #"^(?:please\s+)?(?:(?:can you)\s+)?(?:take me to|navigate to|go to|guide me to|how do i get to|i want to go to)\s*(?:the\s+)?"#
        destination = destination.replacingOccurrences(of: chinese, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        destination = destination.replacingOccurrences(of: english, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        return destination.isEmpty ? original : destination
    }
}

// Shared by LocationProvider and tests to validate whether a location can be used for navigation.
enum FixCheck: Equatable {
    case ok, invalid, simulated, stale, inaccurate

    var reason: String {
        switch self {
        case .ok: "usable"
        case .invalid: "invalid coordinates"
        case .simulated: "simulated location"
        case .stale: "location too old"
        case .inaccurate: "not accurate enough"
        }
    }
}

enum FixFilter {
    // Ignore locations with worse accuracy; GPS can drift by tens of meters between tall buildings.
    static let maxAccuracyM = 65.0
    // Ignore older locations; the system may initially provide a cached fix.
    static let maxAgeS = 10.0

    // Pass nil when accuracy or age is unavailable; ESP32 messages may omit them.
    static func check(
        lat: Double, lng: Double, accuracy: Double?, age: Double?,
        simulated: Bool = false, allowSimulated: Bool = false
    ) -> FixCheck {
        guard lat.isFinite, lng.isFinite, abs(lat) <= 90, abs(lng) <= 180, lat != 0 || lng != 0 else { return .invalid }
        if let accuracy, !(accuracy >= 0) { return .invalid }
        if simulated && !allowSimulated { return .simulated }
        if let age, age > maxAgeS { return .stale }
        if let accuracy, !simulated, accuracy > maxAccuracyM { return .inaccurate }
        return .ok
    }
}

struct RouteProgress {
    let step: Int
    let toNextM: Double
    let leftM: Double
    let offRouteM: Double
}

// Tracks the current route step, distance to the next turn, and distance from the route.
struct RouteTracker {
    // Limit forward lookahead to avoid skipping ahead when the route loops back.
    static let lookaheadSteps = 3

    private let paths: [[LatLng]]
    private let segmentLengths: [[Double]]
    private let stepLengths: [Double]
    private(set) var current = 0

    init(steps: [RouteStep], origin: LatLng) {
        var paths: [[LatLng]] = []
        var previous = origin
        for step in steps {
            var points = step.polyline
            if points.count < 2 {
                // Fall back to a straight line between the step's start and end when no polyline is available.
                let start = step.start ?? previous
                points = [start, step.end ?? start]
            }
            paths.append(points)
            previous = points[points.count - 1]
        }
        self.paths = paths
        segmentLengths = paths.map { points in
            (0..<(points.count - 1)).map { Geo.haversineM(points[$0], points[$0 + 1]) }
        }
        stepLengths = segmentLengths.map { $0.reduce(0, +) }
    }

    // Do not advance the step when farther than snapM from the route, to avoid GPS jumps corrupting progress.
    mutating func locate(_ position: LatLng, snapM: Double) -> RouteProgress {
        var best: (distance: Double, step: Int, segment: Int, t: Double)?
        let last = min(paths.count, current + 1 + Self.lookaheadSteps)
        for i in current..<last {
            let points = paths[i]
            for k in 0..<(points.count - 1) {
                let (distance, t) = Self.projectOrigin(Self.toXY(points[k], position), Self.toXY(points[k + 1], position))
                // At a turn, equal distances keep the tracker on the earlier step.
                if best == nil || distance < best!.distance {
                    best = (distance, i, k, t)
                }
            }
        }
        guard let best else { return RouteProgress(step: current, toNextM: 0, leftM: 0, offRouteM: 0) }

        let step: Int
        let toNext: Double
        if best.distance > snapM {
            // Keep the current step and estimate the remaining distance as a straight line when off route.
            step = current
            toNext = Geo.haversineM(position, paths[step][paths[step].count - 1])
        } else {
            current = best.step
            step = best.step
            let lengths = segmentLengths[step]
            toNext = (1 - best.t) * lengths[best.segment] + lengths[(best.segment + 1)...].reduce(0, +)
        }
        let left = toNext + stepLengths[(step + 1)...].reduce(0, +)
        return RouteProgress(step: step, toNextM: toNext, leftM: left, offRouteM: best.distance)
    }

    // Project to a local plane in meters; this is accurate enough over a few kilometers.
    private static func toXY(_ point: LatLng, _ center: LatLng) -> (Double, Double) {
        let x = (point.lng - center.lng) * .pi / 180 * cos(center.lat * .pi / 180) * Geo.earthRadiusM
        let y = (point.lat - center.lat) * .pi / 180 * Geo.earthRadiusM
        return (x, y)
    }

    // Return the distance from the origin to segment ab and t, the closest point's position along the segment (0...1).
    private static func projectOrigin(_ a: (Double, Double), _ b: (Double, Double)) -> (Double, Double) {
        let dx = b.0 - a.0, dy = b.1 - a.1
        let length2 = dx * dx + dy * dy
        let t = length2 == 0 ? 0 : max(0, min(1, -(a.0 * dx + a.1 * dy) / length2))
        return (hypot(a.0 + t * dx, a.1 + t * dy), t)
    }
}

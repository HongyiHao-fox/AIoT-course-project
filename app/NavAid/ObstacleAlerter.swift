import CoreGraphics
import Foundation

struct Sighting {
    let label: String
    let box: CGRect
}

// During navigation, use multiple YOLO frames to alert about pedestrians, bicycles, and cars ahead.
// Detection IDs change each frame; associate objects across frames by class and box overlap (IoU) or center distance.
// Report only visible facts (for example, "Bicycle ahead."); do not estimate distance or collision risk.
// A near object on one side gets a short move-away advice: on the left → "Go right.", on the right → "Go left.".
// The center alert comes first; no advice when both sides have near objects.
struct ObstacleAlerter {
    struct Settings {
        // Alert only if the object is centered in this frame and at least centerHits of the last confirmFrames valid frames.
        var confirmFrames = 3
        var centerHits = 2
        // Maximum span of frames used for confirmation; ESP32 video runs at about 0.5–1 fps.
        var confirmSpan: TimeInterval = 5
        // A previously announced object is considered gone after at least leaveFrames new frames and leaveTime seconds outside center or unseen.
        var leaveFrames = 2
        var leaveTime: TimeInterval = 1.5
        // Use wider exit bounds than entry bounds to avoid treating edge jitter as departure.
        var leaveMargin = 0.05
        // Minimum interval between alerts for the same object, in seconds.
        var cooldown: TimeInterval = 10
        // Minimum interval between alerts for the same class, in seconds; nearby bicycles are announced together.
        var sameLabelGap: TimeInterval = 5
        // Ignore a frame if processing finishes this long after it was received.
        var freshness: TimeInterval = 1.5
        // After this long without a frame, discard unconfirmed candidates but keep confirmed objects.
        var candidateGap: TimeInterval = 5
        // Reset all tracking after this long without a frame.
        var sceneGap: TimeInterval = 30
        // Remove an unannounced object after this long without seeing it, in seconds.
        var forget: TimeInterval = 6
        // Ignore boxes smaller than this image-area fraction; they are likely distant or false detections.
        var minArea = 0.01
        // Match across frames when classes agree and IoU is large enough or normalized center distance is small enough.
        var matchIoU = 0.2
        var matchDistance = 0.2
        // Side advice only for boxes at least this big (a bigger box usually means a nearer object).
        var adviceMinArea = 0.05
        // Minimum interval between two advices for the same direction, in seconds.
        var sameAdviceGap: TimeInterval = 5
    }

    static let phrases = ["person": "Pedestrian ahead.", "bicycle": "Bicycle ahead.", "car": "Car ahead."]
    // Move away from the object: the advice names the other side.
    static let advice = [Zone.left: "Go right.", Zone.right: "Go left."]

    enum Zone {
        case left, center, right
    }

    private struct Track {
        let label: String
        var box: CGRect
        var lastSeen: TimeInterval
        // zone is nil when the object was not seen in that frame.
        var hits: [(time: TimeInterval, zone: Zone?)] = []
        var announced = false
        var lastAlert: TimeInterval?
        var outsideFrames = 0
        var outsideSince: TimeInterval?
        // Side advice, tracked separately from the center alert.
        var advisedZone: Zone?
        var lastAdvice: TimeInterval?
        var awayFrames = 0
        var awaySince: TimeInterval?
    }

    var settings = Settings()
    private var tracks: [Track] = []
    private var lastFrame: TimeInterval?
    private var lastLabelAlert: [String: TimeInterval] = [:]
    private var lastAdviceAlert: [Zone: TimeInterval] = [:]

    // Test hook: tracking must be empty once navigation ends.
    var trackCount: Int { tracks.count }

    mutating func reset() {
        tracks = []
        lastFrame = nil
        lastLabelAlert = [:]
        lastAdviceAlert = [:]
    }

    // Process a frame; time is when it was fully received and now is the current time. Returns at most one alert.
    mutating func update(_ sightings: [Sighting], at time: TimeInterval, now: TimeInterval) -> String? {
        guard now - time <= settings.freshness else { return nil }
        if let lastFrame {
            guard time > lastFrame else { return nil }
            let gap = time - lastFrame
            if gap > settings.sceneGap {
                tracks = []
            } else if gap > settings.candidateGap {
                tracks.removeAll { !$0.announced }
            }
        }
        lastFrame = time

        let targets = sightings.filter {
            Self.phrases[$0.label] != nil && Double($0.box.width * $0.box.height) >= settings.minArea
        }
        var seen = [Bool](repeating: false, count: tracks.count)
        var used = [Bool](repeating: false, count: targets.count)
        for (trackIndex, targetIndex) in match(targets) {
            seen[trackIndex] = true
            used[targetIndex] = true
            tracks[trackIndex].box = targets[targetIndex].box
            tracks[trackIndex].lastSeen = time
        }
        for index in tracks.indices {
            record(&tracks[index], visible: seen[index], at: time)
        }
        for (index, target) in targets.enumerated() where !used[index] {
            var track = Track(label: target.label, box: target.box, lastSeen: time)
            record(&track, visible: true, at: time)
            tracks.append(track)
        }
        tracks.removeAll { !$0.announced && $0.advisedZone == nil && time - $0.lastSeen > settings.forget }
        return alert(at: time) ?? advise(at: time)
    }

    static func zone(_ box: CGRect) -> Zone {
        switch Obstacle.position(midX: Double(box.midX)) {
        case "left": return .left
        case "right": return .right
        default: return .center
        }
    }

    // Seen in the given zone in at least centerHits of the recent frames, and in that zone in the last one.
    private func confirmed(_ track: Track, in zone: Zone, at time: TimeInterval) -> Bool {
        guard track.hits.last?.zone == zone else { return false }
        let recent = track.hits.filter { time - $0.time <= settings.confirmSpan }
        return recent.filter { $0.zone == zone }.count >= settings.centerHits
    }

    private func isClearlyOutside(_ box: CGRect) -> Bool {
        let x = Double(box.midX)
        return x < Obstacle.leftEdge - settings.leaveMargin || x > Obstacle.rightEdge + settings.leaveMargin
    }

    // Clearly left the advised side, with the same margin as the center alert.
    private func isClearlyAway(_ box: CGRect, from zone: Zone) -> Bool {
        let x = Double(box.midX)
        switch zone {
        case .left: return x > Obstacle.leftEdge + settings.leaveMargin
        case .right: return x < Obstacle.rightEdge - settings.leaveMargin
        case .center: return isClearlyOutside(box)
        }
    }

    private func record(_ track: inout Track, visible: Bool, at time: TimeInterval) {
        let zone = visible ? Self.zone(track.box) : nil
        let center = zone == .center
        track.hits.append((time, zone))
        if track.hits.count > settings.confirmFrames { track.hits.removeFirst(track.hits.count - settings.confirmFrames) }
        recordAdvice(&track, visible: visible, zone: zone, at: time)
        guard track.announced else { return }
        if !visible || isClearlyOutside(track.box) {
            track.outsideFrames += 1
            track.outsideSince = track.outsideSince ?? time
        } else if center {
            track.outsideFrames = 0
            track.outsideSince = nil
        }
        if track.outsideFrames >= settings.leaveFrames, let since = track.outsideSince, time - since >= settings.leaveTime {
            track.announced = false
            track.hits = []
            track.outsideFrames = 0
            track.outsideSince = nil
        }
    }

    // An advised object counts as gone from its side after leaveFrames frames and leaveTime seconds away from it or unseen.
    private func recordAdvice(_ track: inout Track, visible: Bool, zone: Zone?, at time: TimeInterval) {
        guard let advised = track.advisedZone else { return }
        if !visible || isClearlyAway(track.box, from: advised) {
            track.awayFrames += 1
            track.awaySince = track.awaySince ?? time
        } else if zone == advised {
            track.awayFrames = 0
            track.awaySince = nil
        }
        if track.awayFrames >= settings.leaveFrames, let since = track.awaySince, time - since >= settings.leaveTime {
            track.advisedZone = nil
            track.awayFrames = 0
            track.awaySince = nil
        }
    }

    private mutating func alert(at time: TimeInterval) -> String? {
        var best: Int?
        for (index, track) in tracks.enumerated() where !track.announced {
            guard confirmed(track, in: .center, at: time) else { continue }
            if let last = track.lastAlert, time - last < settings.cooldown { continue }
            if let last = lastLabelAlert[track.label], time - last < settings.sameLabelGap { continue }
            if best == nil || Self.area(track.box) > Self.area(tracks[best!].box) { best = index }
        }
        guard let best else { return nil }
        let label = tracks[best].label
        lastLabelAlert[label] = time
        // Same-class objects confirmed in the center in this frame count as announced together.
        for index in tracks.indices where tracks[index].label == label && !tracks[index].announced {
            if index == best || confirmed(tracks[index], in: .center, at: time) {
                tracks[index].announced = true
                tracks[index].lastAlert = time
                tracks[index].outsideFrames = 0
                tracks[index].outsideSince = nil
            }
        }
        return Self.phrases[label]
    }

    // Side advice for the biggest near object confirmed on one side. Nothing when both sides have near objects in this frame.
    private mutating func advise(at time: TimeInterval) -> String? {
        let near = tracks.filter { $0.lastSeen == time && Self.area($0.box) >= settings.adviceMinArea }
        let busy = Set(near.compactMap { $0.hits.last?.zone })
        if busy.contains(.left) && busy.contains(.right) { return nil }
        var best: Int?
        var bestZone: Zone?
        for (index, track) in tracks.enumerated() where track.advisedZone == nil && Self.area(track.box) >= settings.adviceMinArea {
            guard let zone = track.hits.last?.zone, zone != .center, confirmed(track, in: zone, at: time) else { continue }
            if let last = track.lastAdvice, time - last < settings.cooldown { continue }
            if let last = lastAdviceAlert[zone], time - last < settings.sameAdviceGap { continue }
            if best == nil || Self.area(track.box) > Self.area(tracks[best!].box) {
                best = index
                bestZone = zone
            }
        }
        guard best != nil, let zone = bestZone else { return nil }
        lastAdviceAlert[zone] = time
        // Every near object confirmed on the same side counts as advised together.
        for index in tracks.indices where tracks[index].advisedZone == nil && Self.area(tracks[index].box) >= settings.adviceMinArea
            && confirmed(tracks[index], in: zone, at: time) {
            tracks[index].advisedZone = zone
            tracks[index].lastAdvice = time
            tracks[index].awayFrames = 0
            tracks[index].awaySince = nil
        }
        return Self.advice[zone]
    }

    // Pair objects of the same class by center distance, using each box at most once.
    private func match(_ targets: [Sighting]) -> [(Int, Int)] {
        var pairs: [(track: Int, target: Int, distance: Double, iou: Double)] = []
        for (trackIndex, track) in tracks.enumerated() {
            for (targetIndex, target) in targets.enumerated() where target.label == track.label {
                let distance = Self.centerDistance(track.box, target.box)
                let iou = Self.iou(track.box, target.box)
                if iou >= settings.matchIoU || distance <= settings.matchDistance {
                    pairs.append((trackIndex, targetIndex, distance, iou))
                }
            }
        }
        pairs.sort { $0.distance != $1.distance ? $0.distance < $1.distance : $0.iou > $1.iou }
        var usedTracks = Set<Int>(), usedTargets = Set<Int>()
        var result: [(Int, Int)] = []
        for pair in pairs where !usedTracks.contains(pair.track) && !usedTargets.contains(pair.target) {
            usedTracks.insert(pair.track)
            usedTargets.insert(pair.target)
            result.append((pair.track, pair.target))
        }
        return result
    }

    private static func area(_ box: CGRect) -> Double {
        Double(box.width * box.height)
    }

    static func centerDistance(_ a: CGRect, _ b: CGRect) -> Double {
        Double(hypot(a.midX - b.midX, a.midY - b.midY))
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let overlap = a.intersection(b)
        guard !overlap.isNull else { return 0 }
        let shared = area(overlap)
        let union = area(a) + area(b) - shared
        return union > 0 ? shared / union : 0
    }
}

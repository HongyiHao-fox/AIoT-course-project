import CoreGraphics
import Foundation

struct Sighting {
    let label: String
    let box: CGRect
}

// 导航时根据 YOLO 的多帧结果提醒正前方的行人、自行车、汽车。
// 每次检测的 Obstacle.id 都是新的，跨帧靠 类别 + 框的重叠（IoU）或中心距离 把同一个目标连起来。
// 只说看得到的事实（"Bicycle ahead."），不估距离、不判断会不会撞
struct ObstacleAlerter {
    struct Settings {
        // 最近 confirmFrames 个有效画面里，同一目标至少 centerHits 次在中间，而且这一帧也在中间，才提醒
        var confirmFrames = 3
        var centerHits = 2
        // 参与确认的画面最多跨多久（秒）。ESP32 视频大约 0.5–1 帧/秒，3 帧跨 2–4 秒
        var confirmSpan: TimeInterval = 5
        // 提醒过的目标：连续至少 leaveFrames 帧新画面、至少 leaveTime 秒都显示它不在中间（或看不到），才算离开
        var leaveFrames = 2
        var leaveTime: TimeInterval = 1.5
        // 离开要比进入多偏一点：中间是 0.4–0.6，离开要到 0.35 以左或 0.65 以右，在边界抖动不算离开
        var leaveMargin = 0.05
        // 同一个目标两次提醒至少隔多久（秒）
        var cooldown: TimeInterval = 10
        // 同一类别两次提醒至少隔多久（秒）：两辆自行车一起进来只说一次
        var sameLabelGap: TimeInterval = 5
        // 画面收齐以后过了这么久（秒）才处理完，就不用了
        var freshness: TimeInterval = 1.5
        // 超过这么久（秒）没有新画面（例如 ESP32 在收或播语音，暂停了视频）：还没确认的候选作废，确认过的保留
        var candidateGap: TimeInterval = 5
        // 超过这么久（秒）没有新画面：全部重来
        var sceneGap: TimeInterval = 30
        // 没提醒过的目标多久没看到就删掉（秒）
        var forget: TimeInterval = 6
        // 框太小（占画面比例）不算：太远或误检
        var minArea = 0.01
        // 跨帧匹配：同一类别，IoU 至少这么大，或者中心距离（画面宽高为 1）不超过这么远
        var matchIoU = 0.2
        var matchDistance = 0.2
    }

    static let phrases = ["person": "Pedestrian ahead.", "bicycle": "Bicycle ahead.", "car": "Car ahead."]

    private struct Track {
        let label: String
        var box: CGRect
        var lastSeen: TimeInterval
        var hits: [(time: TimeInterval, center: Bool)] = []
        var announced = false
        var lastAlert: TimeInterval?
        var outsideFrames = 0
        var outsideSince: TimeInterval?
    }

    var settings = Settings()
    private var tracks: [Track] = []
    private var lastFrame: TimeInterval?
    private var lastLabelAlert: [String: TimeInterval] = [:]

    var trackCount: Int { tracks.count }

    mutating func reset() {
        tracks = []
        lastFrame = nil
        lastLabelAlert = [:]
    }

    // 一帧的检测结果；time 是画面收齐的时间，now 是现在。返回要说的话（最多一句）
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
        tracks.removeAll { !$0.announced && time - $0.lastSeen > settings.forget }
        return alert(at: time)
    }

    private func isCenter(_ box: CGRect) -> Bool {
        Obstacle.position(midX: Double(box.midX)) == "center"
    }

    private func isClearlyOutside(_ box: CGRect) -> Bool {
        let x = Double(box.midX)
        return x < Obstacle.leftEdge - settings.leaveMargin || x > Obstacle.rightEdge + settings.leaveMargin
    }

    private func record(_ track: inout Track, visible: Bool, at time: TimeInterval) {
        let center = visible && isCenter(track.box)
        track.hits.append((time, center))
        if track.hits.count > settings.confirmFrames { track.hits.removeFirst(track.hits.count - settings.confirmFrames) }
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

    private mutating func alert(at time: TimeInterval) -> String? {
        var best: Int?
        for (index, track) in tracks.enumerated() where !track.announced {
            guard track.hits.last?.center == true else { continue }
            let recent = track.hits.filter { time - $0.time <= settings.confirmSpan }
            guard recent.filter(\.center).count >= settings.centerHits else { continue }
            if let last = track.lastAlert, time - last < settings.cooldown { continue }
            if let last = lastLabelAlert[track.label], time - last < settings.sameLabelGap { continue }
            if best == nil || Self.area(track.box) > Self.area(tracks[best!].box) { best = index }
        }
        guard let best else { return nil }
        let label = tracks[best].label
        lastLabelAlert[label] = time
        // 同一帧里同类、也已经确认在中间的目标，算这一句一起提醒过了
        for index in tracks.indices where tracks[index].label == label && !tracks[index].announced {
            let track = tracks[index]
            let recent = track.hits.filter { time - $0.time <= settings.confirmSpan }
            if index == best || (track.hits.last?.center == true && recent.filter(\.center).count >= settings.centerHits) {
                tracks[index].announced = true
                tracks[index].lastAlert = time
                tracks[index].outsideFrames = 0
                tracks[index].outsideSince = nil
            }
        }
        return Self.phrases[label]
    }

    // 同类别里按中心距离从近到远配对，一个框只配一个目标（同一帧两辆自行车分得开）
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

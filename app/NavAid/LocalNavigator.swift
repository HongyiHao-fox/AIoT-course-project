import Foundation

// 在 iPhone 上做云端（server/app.py + nav_server.py + device.py）做的事，
// 返回和云端一样的 heard / dest / nav 消息。
// dest、nav 带 trip（每个目的地一个）；nav 还带 route（偏航重算会加一）和 step（走到第几步），播报按它们去重
final class LocalNavigator {
    // 离路线超过这个距离（米）算偏离；GPS 精度差时放宽到精度的 1.5 倍
    static let offRouteM = 25.0
    // 连续几次偏离才重新规划路线，避免 GPS 跳一下就花钱请求 Google
    static let offRouteReadings = 2
    // 离目的地小于这个距离（米）就算到达
    static let arriveM = 15.0
    // 发给 ESP32 的文字最长多少个字符
    static let maxText = 120

    private struct Trip {
        let id: String
        let query: String
        var searched = false
        var destination: Place?
        var route: WalkRoute?
        var routeID = 0
        var routeOrigin: LatLng?
        var tracker: RouteTracker?
        var offRouteCount = 0
        // 到达以后这个行程就结束了：不再请求 Google，也不再给出步骤
        var arrived = false
    }

    private struct NavResult {
        let trip: Trip
        let status: String
        let origin: LatLng
        let progress: RouteProgress?
    }

    private let makeMaps: () -> MapsService
    private var trip: Trip?
    private var tripCount = 0
    private var location: LatLng?
    private var accuracy: Double?
    private var destAnnounced = false
    // 一次只处理一个请求，避免同时搜索两次
    private var queue: Task<Void, Never>?

    init(maps: @escaping () -> MapsService) {
        makeMaps = maps
    }

    // 用户说出（或输入）的目的地
    func setDestination(heard text: String) async throws -> [[String: Any]] {
        try await serially {
            let heard: [String: Any] = ["t": "heard", "text": Self.short(text)]
            let query = Geo.extractDestination(text)
            guard !query.isEmpty else { return [heard, ["t": "dest", "status": "not_understood"]] }
            self.tripCount += 1
            let id = "L\(self.tripCount)"
            self.trip = Trip(id: id, query: query)
            self.destAnnounced = false
            guard let location = self.location else {
                return [
                    heard,
                    ["t": "dest", "status": "waiting_for_gps", "query": Self.short(query), "trip": id],
                    ["t": "nav", "status": "waiting_for_gps", "trip": id],
                ]
            }
            guard let result = try await self.update(location) else { return [heard] }
            self.destAnnounced = true
            return [heard, Self.destMessage(result), Self.navMessage(result)]
        }
    }

    // ESP32 的录音：先识别成英文文字，再和输入的目的地一样处理。
    // 识别出错当成没听清（用户会听到请再说一次），原因交给 failed 写日志
    func setDestination(
        recording wav: Data,
        transcriber: Transcriber,
        failed: (Error) -> Void
    ) async throws -> [[String: Any]] {
        let text: String
        do {
            text = try await transcriber.transcribe(wav: wav)
        } catch {
            failed(error)
            text = ""
        }
        return try await setDestination(heard: text)
    }

    // 新的 GPS 位置；accuracy 是精度（米）
    func updateLocation(_ origin: LatLng, accuracy: Double?) async throws -> [[String: Any]] {
        try await serially {
            self.location = origin
            self.accuracy = accuracy
            guard self.trip != nil else { return [["t": "nav", "status": "no_destination"]] }
            guard let result = try await self.update(origin) else { return [] }
            var messages: [[String: Any]] = []
            // 目的地是在没有 GPS 时设置的：第一次有结果时告诉 ESP32 找到的地点
            if !self.destAnnounced {
                messages.append(Self.destMessage(result))
                self.destAnnounced = true
            }
            messages.append(Self.navMessage(result))
            return messages
        }
    }

    // 用户结束导航。正在等 Google 的请求回来后会被丢掉
    @discardableResult
    func endNavigation() -> String? {
        let id = trip?.id
        trip = nil
        destAnnounced = false
        return id
    }

    private func serially(_ work: @escaping () async throws -> [[String: Any]]) async throws -> [[String: Any]] {
        let previous = queue
        let task = Task { () -> Result<[[String: Any]], Error> in
            await previous?.value
            do { return .success(try await work()) } catch { return .failure(error) }
        }
        queue = Task { _ = await task.value }
        return try await task.value.get()
    }

    // 返回 nil：等 Google 的时候行程被结束或换掉了
    private func update(_ origin: LatLng) async throws -> NavResult? {
        guard var trip else { throw MapsError(message: "No destination yet") }
        if trip.arrived { return NavResult(trip: trip, status: "arrived", origin: origin, progress: nil) }
        let maps = makeMaps()
        // 第一次收到 GPS 时才搜索地点，用 GPS 位置做搜索范围
        if !trip.searched {
            trip.destination = try await maps.searchPlace(trip.query, near: origin)
            trip.searched = true
        }
        var progress: RouteProgress?
        if let destination = trip.destination {
            var threshold = Self.offRouteM
            if let accuracy, accuracy > 0 { threshold = max(threshold, 1.5 * accuracy) }
            if var tracker = trip.tracker {
                let located = tracker.locate(origin, snapM: threshold)
                trip.tracker = tracker
                progress = located
                trip.offRouteCount = located.offRouteM > threshold ? trip.offRouteCount + 1 : 0
            }
            if Self.needsRoute(trip, origin) {
                let route = try await maps.walkRoute(from: origin, to: destination.location)
                trip.route = route
                trip.routeOrigin = origin
                trip.offRouteCount = 0
                if let steps = route?.steps, !steps.isEmpty {
                    trip.routeID += 1
                    var tracker = RouteTracker(steps: steps, origin: origin)
                    progress = tracker.locate(origin, snapM: threshold)
                    trip.tracker = tracker
                } else {
                    trip.tracker = nil
                    progress = nil
                }
            }
        }
        guard self.trip?.id == trip.id else { return nil }
        var status = trip.destination == nil ? "place_not_found" : (trip.route == nil ? "route_not_found" : "ok")
        if status == "ok", Self.hasArrived(origin, trip) {
            trip.arrived = true
            status = "arrived"
        }
        self.trip = trip
        return NavResult(trip: trip, status: status, origin: origin, progress: progress)
    }

    private static func needsRoute(_ trip: Trip, _ origin: LatLng) -> Bool {
        if trip.route != nil { return trip.offRouteCount >= offRouteReadings }
        // 还没有路线（或上次没找到）：离上次尝试的地方足够远才再试
        guard let last = trip.routeOrigin else { return true }
        return Geo.haversineM(origin, last) >= offRouteM
    }

    // 离地点坐标近，或者离路线终点近（地点坐标可能在建筑里面）
    private static func hasArrived(_ origin: LatLng, _ trip: Trip) -> Bool {
        guard let destination = trip.destination else { return false }
        var targets = [destination.location]
        if let end = trip.route?.steps.last?.end { targets.append(end) }
        return targets.contains { Geo.haversineM(origin, $0) <= arriveM }
    }

    // MARK: - 发给 ESP32 的消息（移植自 server/device.py）

    static func short(_ text: String?) -> String {
        let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count <= maxText ? text : String(text.prefix(maxText - 3)) + "..."
    }

    private static func destMessage(_ result: NavResult) -> [String: Any] {
        let trip = result.trip
        if let destination = trip.destination {
            return ["t": "dest", "status": "ok", "name": short(destination.name), "trip": trip.id]
        }
        return ["t": "dest", "status": result.status, "query": short(trip.query), "trip": trip.id]
    }

    // 把完整路线变成一条短指令：现在怎么走、多少米后做什么
    private static func navMessage(_ result: NavResult) -> [String: Any] {
        let trip = result.trip
        if result.status == "arrived" {
            return ["t": "nav", "status": "arrived", "name": short(trip.destination?.name), "trip": trip.id]
        }
        guard result.status == "ok", let destination = trip.destination, let route = trip.route else {
            return ["t": "nav", "status": result.status, "trip": trip.id]
        }
        let steps = route.steps
        guard !steps.isEmpty else { return ["t": "nav", "status": "route_not_found", "trip": trip.id] }

        let index = min(max(result.progress?.step ?? 0, 0), steps.count - 1)
        let current = steps[index]
        let inM: Double
        if let progress = result.progress {
            inM = progress.toNextM
        } else if let end = current.end {
            inM = Geo.haversineM(result.origin, end)
        } else {
            inM = Double(current.distanceM)
        }
        var message: [String: Any] = [
            "t": "nav",
            "status": "ok",
            "trip": trip.id,
            "route": trip.routeID,
            "step": index,
            "now": short(current.instruction),
            "in_m": Int(inM.rounded()),
            "left_m": Int((result.progress?.leftM ?? Double(route.distanceM)).rounded()),
        ]
        if let note = notesText(current) { message["note"] = note }
        if index + 1 < steps.count {
            let following = steps[index + 1]
            message["maneuver"] = following.maneuver.isEmpty ? "STRAIGHT" : following.maneuver
            message["next"] = short(following.instruction)
            if let nextNote = notesText(following) { message["next_note"] = nextNote }
        } else {
            message["maneuver"] = "ARRIVE"
            message["next"] = short(destination.name)
        }
        return message
    }

    private static func notesText(_ step: RouteStep) -> String? {
        let notes = step.notes.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return notes.isEmpty ? nil : short(notes.joined(separator: "; "))
    }
}

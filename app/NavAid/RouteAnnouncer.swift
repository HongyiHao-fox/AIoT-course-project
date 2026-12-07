import Foundation

// 导航消息每 2 秒来一条，这里只挑出需要说出来的英文句子。
// 按 行程（trip）、路线（route，偏航重算会换）、步骤（step）去重：
// 原地不动、重复的 GPS、路口附近的漂移都不会重复播报；两个连着的左转是两个不同的步骤，各说各的
struct RouteAnnouncer {
    struct Phrase: Equatable {
        let text: String
        let scope: SpeechScope
    }

    // 离下一个转弯这么近（米）时提前提醒一次
    static let remindMeters = 20
    // 步行速度约 80 米/分钟
    static let metersPerMinute = 80.0
    static let endedMemory = 20

    private(set) var trip: String?
    private(set) var route: Int?
    private(set) var step: Int?
    private(set) var arrived = false
    private var ended: [String] = []
    private var destinationName: String?
    private var overviewPending = false
    private var reminded: Int?
    private var waitingSpoken = false
    private var problemsSpoken: Set<String> = []
    // 旧版云端的消息没有 trip / route / step：按目的地回复和指令文字来分
    private var legacyTrips = 0
    private var legacyStep = 0
    private var legacyText: String?

    // 路线已经就绪、还没到达的行程：这时才做视觉提醒
    var navigatingTrip: String? {
        route != nil && !arrived ? trip : nil
    }

    func isCurrent(_ scope: SpeechScope) -> Bool {
        switch scope {
        case .always: return true
        case .trip(let id): return trip == id
        case .waiting(let id): return trip == id && route == nil && !arrived
        case .route(let id, let routeID): return trip == id && route == routeID && !arrived
        case .step(let id, let routeID, let stepID): return trip == id && route == routeID && step == stepID && !arrived
        case .navigating(let id): return navigatingTrip == id
        }
    }

    mutating func handle(_ message: [String: Any]) -> [Phrase] {
        let status = message["status"] as? String ?? ""
        switch message["t"] as? String {
        case "dest": return dest(status, message)
        case "nav": return nav(status, message)
        default: return []
        }
    }

    // 用户结束导航
    mutating func end() -> [Phrase] {
        guard let id = trip else { return [] }
        finish(id)
        return [Phrase(text: "Navigation ended.", scope: .always)]
    }

    private mutating func dest(_ status: String, _ message: [String: Any]) -> [Phrase] {
        if status == "not_understood" {
            return [Phrase(text: "Sorry, I didn’t catch that. Please say it again.", scope: .always)]
        }
        guard let id = adopt(message, newTrip: true) else { return [] }
        switch status {
        case "ok":
            if route == nil && !arrived {
                destinationName = message["name"] as? String
                overviewPending = true
            }
            return []
        case "waiting_for_gps":
            guard !waitingSpoken, route == nil else { return [] }
            waitingSpoken = true
            return [Phrase(text: "Got it. Waiting for GPS.", scope: .waiting(id))]
        case "place_not_found":
            return problem(status, id)
        default:
            return []
        }
    }

    private mutating func nav(_ status: String, _ message: [String: Any]) -> [Phrase] {
        switch status {
        case "no_destination":
            // 导航那边没有目的地了（例如云端重启）：不再提醒，也不说话
            if let id = trip, message["trip"] == nil { finish(id) }
            return []
        case "ok", "arrived", "route_not_found", "place_not_found", "waiting_for_gps":
            break
        default:
            return []
        }
        guard let id = adopt(message, newTrip: false), !arrived else { return [] }
        switch status {
        case "ok":
            return progress(id, message)
        case "arrived":
            arrived = true
            let name = message["name"] as? String ?? destinationName ?? "your destination"
            return [Phrase(text: "You’ve arrived at \(name).", scope: .trip(id))]
        case "route_not_found", "place_not_found":
            return problem(status, id)
        default:
            return []
        }
    }

    private mutating func progress(_ id: String, _ message: [String: Any]) -> [Phrase] {
        let now = message["now"] as? String ?? ""
        let routeID = (message["route"] as? NSNumber)?.intValue ?? 0
        let stepID = (message["step"] as? NSNumber)?.intValue ?? legacyStepID(now)
        let inM = (message["in_m"] as? NSNumber)?.intValue ?? 0
        var phrases: [Phrase] = []
        var prefix = ""

        if route != routeID {
            if route != nil { prefix = "Route updated. " }
            route = routeID
            step = nil
            reminded = nil
            if overviewPending {
                overviewPending = false
                let leftM = (message["left_m"] as? NSNumber)?.intValue ?? inM
                phrases.append(Phrase(text: Self.overview(destinationName, leftM: leftM), scope: .route(id, routeID)))
            }
        }

        // 同一条路线里步骤只会往前走，编号变小的是迟到的旧消息
        if let current = step, stepID < current { return phrases }
        if step != stepID {
            step = stepID
            if !now.isEmpty || !prefix.isEmpty {
                let text = prefix + Self.sentence(now) + Self.extra(message["note"])
                phrases.append(Phrase(text: text.trimmingCharacters(in: .whitespaces), scope: .step(id, routeID, stepID)))
            }
        }

        if inM <= Self.remindMeters, reminded != stepID, message["maneuver"] as? String != "ARRIVE",
           let next = message["next"] as? String, !next.isEmpty {
            reminded = stepID
            let text = "In \(Self.reminderMeters(inM)) meters, \(Self.lowercasedVerb(Self.sentence(next)))"
                + Self.extra(message["next_note"])
            phrases.append(Phrase(text: text, scope: .step(id, routeID, stepID)))
        }
        return phrases
    }

    private mutating func problem(_ status: String, _ id: String) -> [Phrase] {
        guard problemsSpoken.insert(status).inserted else { return [] }
        let text = status == "route_not_found"
            ? "Sorry, no walking route was found."
            : "Sorry, I couldn’t find that place. Please try again."
        return [Phrase(text: text, scope: .trip(id))]
    }

    // 这条消息属于哪个行程。结束或被换掉的行程返回 nil（迟到的旧消息不播）
    private mutating func adopt(_ message: [String: Any], newTrip: Bool) -> String? {
        let id: String
        if let given = message["trip"] {
            id = "\(given)"
        } else if newTrip || trip == nil {
            legacyTrips += 1
            id = "legacy-\(legacyTrips)"
        } else {
            return trip
        }
        if ended.contains(id) { return nil }
        if id != trip {
            if let old = trip { finish(old) }
            trip = id
        }
        return id
    }

    private mutating func finish(_ id: String) {
        ended.append(id)
        if ended.count > Self.endedMemory { ended.removeFirst(ended.count - Self.endedMemory) }
        trip = nil
        route = nil
        step = nil
        arrived = false
        destinationName = nil
        overviewPending = false
        reminded = nil
        waitingSpoken = false
        problemsSpoken = []
        legacyText = nil
    }

    private mutating func legacyStepID(_ now: String) -> Int {
        if now != legacyText {
            legacyText = now
            legacyStep += 1
        }
        return legacyStep
    }

    // MARK: - 英文句子

    static func overview(_ name: String?, leftM: Int) -> String {
        let target = name.map { "Route to \($0)" } ?? "Route ready"
        return "\(target): \(distanceText(leftM)), \(durationText(leftM))."
    }

    // 一小时以内说分钟；再长说小时，分钟按 5 分钟取整（about 2 hours 10 minutes）
    static func durationText(_ meters: Int) -> String {
        let minutes = max(1, Int((Double(meters) / metersPerMinute).rounded()))
        guard minutes >= 60 else { return minutes == 1 ? "about 1 minute" : "about \(minutes) minutes" }
        let rounded = Int((Double(minutes) / 5).rounded()) * 5
        let hours = rounded / 60 == 1 ? "1 hour" : "\(rounded / 60) hours"
        return rounded % 60 == 0 ? "about \(hours)" : "about \(hours) \(rounded % 60) minutes"
    }

    // 100 米以内按 5 米取整，1 公里以内按 10 米，再远用公里
    static func distanceText(_ meters: Int) -> String {
        let unit = meters < 100 ? 5 : 10
        let rounded = max(unit, Int((Double(meters) / Double(unit)).rounded()) * unit)
        guard rounded >= 1000 else { return "\(rounded) meters" }
        let km = (Double(meters) / 100).rounded() / 10
        return km == km.rounded() ? "\(Int(km)) kilometer\(km == 1 ? "" : "s")" : "\(km) kilometers"
    }

    static func reminderMeters(_ meters: Int) -> Int {
        max(5, Int((Double(meters) / 5).rounded()) * 5)
    }

    static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return "" }
        return ".!?".contains(last) ? trimmed : trimmed + "."
    }

    private static func extra(_ note: Any?) -> String {
        guard let note = note as? String, !note.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        return " " + sentence(note)
    }

    // Google 的英文指令以动词开头（Turn left onto Broadway）：放到 "In 20 meters, " 后面要小写
    private static let verbs: Set<String> = [
        "turn", "head", "continue", "slight", "sharp", "keep", "take", "walk", "cross", "make",
        "go", "enter", "exit", "use", "follow", "merge", "proceed", "bear", "at", "pass", "u-turn",
    ]

    private static func lowercasedVerb(_ text: String) -> String {
        let first = text.prefix { $0.isLetter || $0 == "-" }.lowercased()
        guard verbs.contains(first) else { return text }
        return text.prefix(1).lowercased() + text.dropFirst()
    }
}

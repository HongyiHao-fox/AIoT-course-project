import Foundation

// 云端每 2 秒发一条 nav，这里只挑出需要说出来的句子
struct RouteAnnouncer {
    static let remindMeters = 20
    // 步行速度约 80 米/分钟
    static let metersPerMinute = 80.0

    private var foundDestination: String?
    private var currentStep: String?
    private var remindedStep: String?
    private var arrivedSpoken = false
    private var lastProblem: String?

    mutating func phrases(for reply: [String: Any]) -> [String] {
        let status = reply["status"] as? String ?? ""
        switch reply["t"] as? String {
        case "dest":
            return destPhrases(status: status, reply: reply)
        case "nav":
            return navPhrases(status: status, reply: reply)
        default:
            return []
        }
    }

    private mutating func destPhrases(status: String, reply: [String: Any]) -> [String] {
        switch status {
        case "ok":
            foundDestination = reply["name"] as? String ?? "目的地"
            currentStep = nil
            remindedStep = nil
            arrivedSpoken = false
            lastProblem = nil
            return []
        case "waiting_for_gps":
            return ["已听到目的地，正在等待定位"]
        case "place_not_found":
            return ["没有找到这个地点，请再说一次"]
        case "not_understood":
            return ["没听清，请再说一次"]
        default:
            return []
        }
    }

    private mutating func navPhrases(status: String, reply: [String: Any]) -> [String] {
        switch status {
        case "ok":
            lastProblem = nil
            arrivedSpoken = false
            return stepPhrases(reply)
        case "arrived":
            guard !arrivedSpoken else { return [] }
            arrivedSpoken = true
            currentStep = nil
            foundDestination = nil
            return ["已到达\(reply["name"] as? String ?? "目的地")"]
        case "route_not_found", "place_not_found":
            guard lastProblem != status else { return [] }
            lastProblem = status
            return [status == "route_not_found" ? "找不到步行路线" : "没有找到这个地点"]
        default:
            return []
        }
    }

    private mutating func stepPhrases(_ reply: [String: Any]) -> [String] {
        guard let now = reply["now"] as? String, !now.isEmpty else { return [] }
        let inM = reply["in_m"] as? Int ?? 0
        let next = reply["next"] as? String ?? ""
        let arriving = reply["maneuver"] as? String == "ARRIVE"
        var phrases: [String] = []

        if let name = foundDestination {
            foundDestination = nil
            let leftM = reply["left_m"] as? Int ?? inM
            let minutes = max(1, Int((Double(leftM) / Self.metersPerMinute).rounded()))
            phrases.append("已找到\(name)，全程约\(leftM)米，步行约\(minutes)分钟")
        }

        if now != currentStep {
            currentStep = now
            remindedStep = nil
            var step = now
            if let note = reply["note"] as? String, !note.isEmpty { step += "，\(note)" }
            if inM > Self.remindMeters, !next.isEmpty {
                step += arriving ? "。\(inM)米后到达\(next)" : "。\(inM)米后，\(next)"
            }
            phrases.append(step)
        }

        if inM <= Self.remindMeters, remindedStep != now, !next.isEmpty {
            remindedStep = now
            var reminder = arriving ? "前方\(inM)米到达\(next)" : "前方\(inM)米，\(next)"
            if let note = reply["next_note"] as? String, !note.isEmpty { reminder += "，\(note)" }
            phrases.append(reminder)
        }
        return phrases
    }
}

import Foundation

// Navigation messages arrive every 2 seconds; select only the English sentences that should be spoken.
// Deduplicate by trip, route (changes after off-route recalculation), and step.
// Stationary GPS fixes and drift near intersections do not repeat announcements; distinct consecutive turns are both announced.
struct RouteAnnouncer {
    struct Phrase: Equatable {
        let text: String
        let scope: SpeechScope
    }

    // Announce once when this close to the next turn, in meters.
    static let remindMeters = 20
    // Assumed walking speed: about 80 meters per minute.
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

    // Only issue visual alerts while a route is ready and the trip has not arrived.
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

    // The user ended navigation.
    mutating func end() -> [Phrase] {
        guard let id = trip else { return [] }
        finish(id)
        return [Phrase(text: "Navigation ended.", scope: .always)]
    }

    private mutating func dest(_ status: String, _ message: [String: Any]) -> [Phrase] {
        if status == "not_understood" {
            return [Phrase(text: "Sorry, I didn’t catch that. Please say it again.", scope: .always)]
        }
        guard let id = adopt(message) else { return [] }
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
            // No destination remains; stop alerts and speech.
            if let id = trip, message["trip"] == nil { finish(id) }
            return []
        case "ok", "arrived", "route_not_found", "place_not_found", "waiting_for_gps":
            break
        default:
            return []
        }
        guard let id = adopt(message), !arrived else { return [] }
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
        guard let stepID = (message["step"] as? NSNumber)?.intValue else { return [] }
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

        // Steps only advance within a route, so a lower step number is a stale message.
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

    // Return the trip ID, or nil if missing, ended, or replaced; stale messages are not announced.
    private mutating func adopt(_ message: [String: Any]) -> String? {
        guard let given = message["trip"] else { return nil }
        let id = "\(given)"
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
    }

    // MARK: - English sentences

    static func overview(_ name: String?, leftM: Int) -> String {
        let target = name.map { "Route to \($0)" } ?? "Route ready"
        return "\(target): \(distanceText(leftM)), \(durationText(leftM))."
    }

    // Durations under an hour use minutes; longer durations use hours and round minutes to 5-minute increments.
    static func durationText(_ meters: Int) -> String {
        let minutes = max(1, Int((Double(meters) / metersPerMinute).rounded()))
        guard minutes >= 60 else { return minutes == 1 ? "about 1 minute" : "about \(minutes) minutes" }
        let rounded = Int((Double(minutes) / 5).rounded()) * 5
        let hours = rounded / 60 == 1 ? "1 hour" : "\(rounded / 60) hours"
        return rounded % 60 == 0 ? "about \(hours)" : "about \(hours) \(rounded % 60) minutes"
    }

    // Round distances under 100 m to 5 m, under 1 km to 10 m, and longer distances to kilometers.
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

    // Google directions start with a capitalized verb; lowercase them after the "In 20 meters, " prefix.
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

import Foundation

// Local navigation calls Google directly and returns heard/dest/nav messages for display, speech, and the ESP32.
// dest and nav messages include a trip ID; nav also includes route and step IDs to deduplicate announcements.
final class LocalNavigator {
    // Consider the user off-route beyond this distance; relax the threshold to 1.5x when GPS accuracy is poor.
    static let offRouteM = 25.0
    // Require consecutive off-route fixes before replanning to avoid unnecessary Google requests from GPS jumps.
    static let offRouteReadings = 2
    // Consider the user arrived within this distance of the destination.
    static let arriveM = 15.0
    // Maximum number of characters sent to the ESP32.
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
        // Once arrived, stop requesting Google routes and providing steps.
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
    // Process one request at a time to avoid duplicate searches.
    private var queue: Task<Void, Never>?

    init(maps: @escaping () -> MapsService) {
        makeMaps = maps
    }

    // Destination spoken or entered by the user.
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

    // Transcribe ESP32 recordings into English, then handle them like entered destinations.
    // Treat transcription errors as unrecognized speech; report the cause through failed for logging.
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

    // New GPS location; accuracy is measured in meters.
    func updateLocation(_ origin: LatLng, accuracy: Double?) async throws -> [[String: Any]] {
        try await serially {
            self.location = origin
            self.accuracy = accuracy
            guard self.trip != nil else { return [["t": "nav", "status": "no_destination"]] }
            guard let result = try await self.update(origin) else { return [] }
            var messages: [[String: Any]] = []
            // If the destination was set before GPS was available, report the found place with the first result.
            if !self.destAnnounced {
                messages.append(Self.destMessage(result))
                self.destAnnounced = true
            }
            messages.append(Self.navMessage(result))
            return messages
        }
    }

    // End navigation; discard any Google request that returns afterward.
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

    // Return nil if navigation ended or the trip changed while waiting for Google.
    private func update(_ origin: LatLng) async throws -> NavResult? {
        guard var trip else { throw MapsError(message: "No destination yet") }
        if trip.arrived { return NavResult(trip: trip, status: "arrived", origin: origin, progress: nil) }
        let maps = makeMaps()
        // Search for a place only after the first GPS fix, using that location as the search bias.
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
        // If no route exists (or the previous search failed), retry only after moving far enough from the last attempt.
        guard let last = trip.routeOrigin else { return true }
        return Geo.haversineM(origin, last) >= offRouteM
    }

    // Arrival is near either the place coordinate or the route endpoint, since a place coordinate may be inside a building.
    private static func hasArrived(_ origin: LatLng, _ trip: Trip) -> Bool {
        guard let destination = trip.destination else { return false }
        var targets = [destination.location]
        if let end = trip.route?.steps.last?.end { targets.append(end) }
        return targets.contains { Geo.haversineM(origin, $0) <= arriveM }
    }

    // MARK: - Messages sent to the ESP32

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

    // Condense the full route into a short instruction: what to do now and what to do after a given distance.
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

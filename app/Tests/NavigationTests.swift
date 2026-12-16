import Foundation

struct WalkEvent {
    let time: Double
    let kind: String
    let point: LatLng
    let accuracy: Double
    let age: Double
    let text: String
    let label: String
    // walk_fixture.py determines whether this fix is usable (the dest event is nil).
    let usable: Bool?
}

struct WalkFixture {
    let place: Place
    let route: WalkRoute
    let events: [WalkEvent]

    init(url: URL) throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let place = json["place"] as! [String: Any]
        self.place = Place(
            name: place["name"] as! String,
            location: LatLng(lat: place["lat"] as! Double, lng: place["lng"] as! Double)
        )
        let route = json["route"] as! [String: Any]
        let steps = (route["steps"] as! [[String: Any]]).map { step -> RouteStep in
            func point(_ value: Any?) -> LatLng? {
                guard let dict = value as? [String: Any] else { return nil }
                return LatLng(lat: dict["latitude"] as! Double, lng: dict["longitude"] as! Double)
            }
            return RouteStep(
                maneuver: step["maneuver"] as! String,
                instruction: step["instruction"] as! String,
                notes: step["notes"] as! [String],
                distanceM: step["distance_m"] as! Int,
                start: point(step["start"]),
                end: point(step["end"]),
                polyline: (step["polyline"] as! [[Double]]).map { LatLng(lat: $0[0], lng: $0[1]) }
            )
        }
        self.route = WalkRoute(distanceM: route["distance_m"] as! Int, steps: steps)
        events = (json["events"] as! [[String: Any]]).map { event in
            WalkEvent(
                time: event["t"] as! Double,
                kind: event["kind"] as! String,
                point: LatLng(lat: event["lat"] as? Double ?? 0, lng: event["lng"] as? Double ?? 0),
                accuracy: (event["acc"] as? NSNumber)?.doubleValue ?? 0,
                age: (event["age"] as? NSNumber)?.doubleValue ?? 0,
                text: event["text"] as? String ?? "",
                label: event["label"] as? String ?? "",
                usable: event["usable"] as? Bool
            )
        }
    }
}

let walkExpected = [
    "Route to Butler Library: 240 meters, about 3 minutes.",
    "Head north on Broadway.",
    "In 20 meters, turn left.",
    "Turn left.",
    "In 20 meters, turn left. Take the stairs.",
    "Turn left. Take the stairs.",
    "You’ve arrived at Butler Library.",
]

struct TimelineRow {
    let time: Double
    let label: String
    let said: [String]
}

func printTimeline(_ rows: [TimelineRow]) {
    var quiet = 0
    for row in rows {
        if row.said.isEmpty && !row.label.contains("rejected") && !row.label.contains("Standing still") && !row.label.contains("GPS drift")
            && !row.label.contains("after arrival") {
            quiet += 1
            continue
        }
        if quiet > 0 {
            print("        (\(quiet) normal GPS fixes, nothing said)")
            quiet = 0
        }
        let said = row.said.isEmpty ? "—" : row.said.map { "\"\($0)\"" }.joined(separator: " ")
        print(String(format: "  %6.1f s  %@  →  %@", row.time, row.label, said))
    }
    if quiet > 0 { print("        (\(quiet) normal GPS fixes, nothing said)") }
}

// Scenario 1: on-device navigation (LocalNavigator with mocked Google responses).
func walkLocal(_ fixture: WalkFixture, traces: URL?) async throws -> (rows: [TimelineRow], rig: VoiceRig, maps: FakeMaps) {
    let rig = VoiceRig()
    let maps = FakeMaps(place: fixture.place) { _ in fixture.route }
    let navigator = LocalNavigator { maps }
    var rows: [TimelineRow] = []
    for event in fixture.events {
        rig.run(until: event.time)
        var messages: [[String: Any]]
        var label = event.label
        if event.kind == "dest" {
            messages = try await navigator.setDestination(heard: event.text)
            label += " (\(event.text))"
        } else {
            let fix = FixFilter.check(lat: event.point.lat, lng: event.point.lng, accuracy: event.accuracy, age: event.age)
            guard fix == .ok else {
                rows.append(TimelineRow(time: event.time, label: "\(label) (\(fix.reason), rejected)", said: []))
                check(event.usable == false, "Python also rejects \"\(event.label)\"")
                continue
            }
            check(event.usable == true, "Python also accepts \"\(event.label)\"")
            messages = try await navigator.updateLocation(event.point, accuracy: event.accuracy)
        }
        let said = messages.flatMap { rig.center.handle($0) }
        rows.append(TimelineRow(time: event.time, label: label, said: said))
    }
    rig.run(until: (fixture.events.last?.time ?? 0) + 20)
    rig.link.writeTrace("walk_local", expect: ["heard": walkExpected], to: traces)
    return (rows, rig, maps)
}

func navigationTests(fixture: WalkFixture, traces: URL?) async throws {
    section("Scenario 1 (on-device navigation): straight, near a corner, standing still, bad fixes, drift at a corner, two left turns in a row, arrival")
    let local = try await walkLocal(fixture, traces: traces)
    printTimeline(local.rows)
    let said = local.rows.flatMap(\.said)
    expectEqual(said, walkExpected, "on-device navigation: spoken sentences and their order")
    expectEqual(Set(said).count, said.count, "on-device navigation: no repeated sentences")
    expectEqual(local.rig.sentTexts, walkExpected, "on-device navigation: sentences sent to the ESP32 speaker and their order")
    expectEqual(local.rig.phoneSaid.map(\.text), walkExpected, "on-device navigation: sentences spoken on the iPhone and their order")
    expectEqual(local.maps.searches, 1, "only one place search for the whole walk")
    expectEqual(local.maps.routeCalls, 1, "only one route request for the whole walk (standing still and drift do not reroute)")
    let reminder = local.rows.first { $0.said.contains("In 20 meters, turn left.") }
    check(reminder?.label.contains("Near the first corner") == true, "the first turn reminder comes with 19 m left (\(reminder?.label ?? "none"))")
    let arrival = local.rows.first { $0.said.contains("You’ve arrived at Butler Library.") }
    check(arrival?.label.contains("Arrived") == true, "says \"You’ve arrived\" on arrival (\(arrival?.label ?? "none"))")

    section("LocalNavigator: trip, route and step numbers")
    try await navigatorUnitTests(fixture)

    section("GPS filter (FixFilter)")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 1), .ok, "normal fix")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: -1, age: 1), .invalid, "negative accuracy (invalid)")
    expectEqual(FixFilter.check(lat: 0, lng: 0, accuracy: 5, age: nil), .invalid, "coordinates 0,0")
    expectEqual(FixFilter.check(lat: 95, lng: -73.96, accuracy: 5, age: nil), .invalid, "latitude out of range")
    expectEqual(FixFilter.check(lat: .nan, lng: -73.96, accuracy: 5, age: nil), .invalid, "NaN")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 66, age: 1), .inaccurate, "accuracy ±66 m")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 65, age: 1), .ok, "accuracy ±65 m (limit)")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 11), .stale, "fix from 11 s ago")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 1, simulated: true), .simulated, "simulated locations are not used")
    expectEqual(
        FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 100, age: 1, simulated: true), .simulated,
        "an inaccurate simulated location is also rejected as simulated"
    )
}

func navigatorUnitTests(_ fixture: WalkFixture) async throws {
    let origin = fixture.route.steps[0].start!
    let maps = FakeMaps(place: fixture.place) { start in
        // After off-route recalculation, route directly from the current location to the destination.
        start == origin ? fixture.route : WalkRoute(distanceM: 300, steps: [
            step("DEPART", "Head west on W 120th St", from: start, to: fixture.route.steps.last!.end!),
        ])
    }
    let navigator = LocalNavigator { maps }

    let waiting = try await navigator.setDestination(heard: "Take me to Butler Library")
    expectEqual(waiting.map { $0["status"] as? String ?? "" }, ["", "waiting_for_gps", "waiting_for_gps"], "waits when there is no GPS")
    let trip1 = waiting[1]["trip"] as? String
    expectEqual(trip1, "L1", "first trip number")
    expectEqual(waiting[2]["trip"] as? String, trip1, "nav and dest belong to the same trip")

    let first = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(first.map { $0["t"] as? String ?? "" }, ["dest", "nav"], "first GPS fix: sends dest again, then nav")
    expectEqual(first[1]["route"] as? Int, 1, "the first route is number 1")
    expectEqual(first[1]["step"] as? Int, 0, "starts at step 0")

    let lost = offset(origin, north: 50, east: 200)
    _ = try await navigator.updateLocation(lost, accuracy: 5)
    expectEqual(maps.routeCalls, 1, "no reroute after leaving the route once (may be a GPS jump)")
    let rerouted = try await navigator.updateLocation(lost, accuracy: 5)
    expectEqual(maps.routeCalls, 2, "reroutes after leaving the route twice in a row")
    expectEqual(rerouted.last?["route"] as? Int, 2, "the route number becomes 2 after rerouting")
    expectEqual(rerouted.last?["trip"] as? String, trip1, "rerouting keeps the same trip")

    var announcer = RouteAnnouncer()
    for message in waiting + first { _ = announcer.handle(message) }
    let reroutePhrases = announcer.handle(rerouted.last!).map(\.text)
    expectEqual(reroutePhrases, ["Route updated. Head west on W 120th St."], "announces the new route after rerouting")

    let end = fixture.route.steps.last!.end!
    let arrived = try await navigator.updateLocation(end, accuracy: 5)
    expectEqual(arrived.last?["status"] as? String, "arrived", "arrival")
    let callsAtArrival = maps.routeCalls
    let after = try await navigator.updateLocation(offset(end, north: 300), accuracy: 5)
    expectEqual(after.last?["status"] as? String, "arrived", "walking away after arrival still means arrived (the trip is over)")
    expectEqual(maps.routeCalls, callsAtArrival, "no more Google requests after arrival")

    let second = try await navigator.setDestination(heard: "Take me to Low Library")
    expectEqual(second[1]["trip"] as? String, "L2", "a new destination gets a new trip number")
    let unclear = try await navigator.setDestination(heard: "   ")
    expectEqual(unclear.last?["status"] as? String, "not_understood", "speech not understood")
    let still = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(still.last?["trip"] as? String, "L2", "speech that was not understood does not affect the current trip")

    expectEqual(navigator.endNavigation(), "L2", "ending navigation returns the trip number")
    let ended = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(ended.map { $0["status"] as? String ?? "" }, ["no_destination"], "no destination after ending")
}

func announcerTests() {
    section("RouteAnnouncer: English sentences (examples from the requirements)")
    var announcer = RouteAnnouncer()
    let trip = "T1"
    func nav(step: Int, now: String, inM: Int, next: String = "Turn left onto Broadway", route: Int = 1, extra: [String: Any] = [:]) -> [String] {
        var message: [String: Any] = [
            "t": "nav", "status": "ok", "trip": trip, "route": route, "step": step, "now": now,
            "in_m": inM, "left_m": inM + 100, "maneuver": "TURN_LEFT", "next": next,
        ]
        message.merge(extra) { $1 }
        return announcer.handle(message).map(\.text)
    }
    expectEqual(announcer.handle(["t": "dest", "status": "ok", "name": "Butler Library", "trip": trip]).map(\.text), [], "says nothing when the destination is found, waits for the route")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 150),
                ["Route to Butler Library: 250 meters, about 3 minutes.", "Head north on Amsterdam Ave."], "route ready: overview + current instruction")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 60), [], "the same step is not repeated")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 19), ["In 20 meters, turn left onto Broadway."], "early reminder")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 12), [], "the reminder is said only once")
    expectEqual(nav(step: 1, now: "Turn left onto Broadway", inM: 200, next: "Turn right onto W 116th St"),
                ["Turn left onto Broadway."], "enters the turn step")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 5), [], "messages from an old step (GPS jumps back) are not repeated")
    expectEqual(announcer.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": trip]).map(\.text),
                ["You’ve arrived at Butler Library."], "arrival")
    expectEqual(announcer.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": trip]).map(\.text), [], "arrival is said only once")
    expectEqual(nav(step: 1, now: "Turn left onto Broadway", inM: 30), [], "no more instructions from the same trip after arrival")

    var other = RouteAnnouncer()
    expectEqual(other.handle(["t": "dest", "status": "waiting_for_gps", "trip": "A"]).map(\.text), ["Got it. Waiting for GPS."], "waiting for GPS")
    expectEqual(other.handle(["t": "nav", "status": "waiting_for_gps", "trip": "A"]).map(\.text), [], "waiting for GPS is said only once")
    expectEqual(other.handle(["t": "nav", "status": "route_not_found", "trip": "A"]).map(\.text), ["Sorry, no walking route was found."], "route not found")
    expectEqual(other.handle(["t": "nav", "status": "route_not_found", "trip": "A"]).map(\.text), [], "the route error is said only once")
    expectEqual(other.handle(["t": "dest", "status": "place_not_found", "trip": "B"]).map(\.text),
                ["Sorry, I couldn’t find that place. Please try again."], "place not found")
    expectEqual(other.handle(["t": "nav", "status": "place_not_found", "trip": "B"]).map(\.text), [], "said only once when both dest and nav report the place was not found")
    expectEqual(other.handle(["t": "dest", "status": "not_understood"]).map(\.text),
                ["Sorry, I didn’t catch that. Please say it again."], "speech not understood")
    expectEqual(other.handle(["t": "nav", "status": "ok", "trip": "A", "route": 1, "step": 0, "now": "Head west", "in_m": 80]).map(\.text),
                [], "late messages from an old trip are not announced after the trip changes")
    expectEqual(other.end().map(\.text), ["Navigation ended."], "navigation ended")
    expectEqual(other.end().map(\.text), [], "ending without a trip says nothing")

    section("RouteAnnouncer: messages without trip / step are not announced")
    var untagged = RouteAnnouncer()
    expectEqual(untagged.handle(["t": "dest", "status": "ok", "name": "Butler Library"]).map(\.text), [], "dest without trip")
    expectEqual(untagged.handle(["t": "nav", "status": "ok", "now": "Head north", "in_m": 50, "left_m": 120, "next": "Turn left"]).map(\.text),
                [], "nav without trip")
    _ = untagged.handle(["t": "dest", "status": "ok", "name": "Butler Library", "trip": "L1"])
    expectEqual(untagged.handle(["t": "nav", "status": "ok", "trip": "L1", "route": 1, "now": "Head north", "in_m": 50, "left_m": 120]).map(\.text),
                [], "nav without step is not announced either")
    expectEqual(untagged.handle(["t": "dest", "status": "not_understood"]).map(\.text),
                ["Sorry, I didn’t catch that. Please say it again."], "not_understood does not need a trip")

    section("Wording of distances and times")
    expectEqual(RouteAnnouncer.distanceText(43), "45 meters", "steps of 5 m below 100 m")
    expectEqual(RouteAnnouncer.distanceText(242), "240 meters", "steps of 10 m below 1 km")
    expectEqual(RouteAnnouncer.distanceText(996), "1 kilometer", "close to 1 km")
    expectEqual(RouteAnnouncer.distanceText(1234), "1.2 kilometers", "kilometers with one decimal")
    expectEqual(RouteAnnouncer.distanceText(2000), "2 kilometers", "whole kilometers")
    expectEqual(RouteAnnouncer.reminderMeters(18), 20, "reminder distance rounded to 5 m")
    expectEqual(RouteAnnouncer.reminderMeters(2), 5, "reminder distance is at least 5 m")
    expectEqual(RouteAnnouncer.overview("Low Library", leftM: 40), "Route to Low Library: 40 meters, about 1 minute.", "singular for 1 minute")
    expectEqual(RouteAnnouncer.overview("New York University", leftM: 10_400),
                "Route to New York University: 10.4 kilometers, about 2 hours 10 minutes.", "uses hours above one hour (NYU from the real-device test)")
    expectEqual(RouteAnnouncer.durationText(Int(59 * RouteAnnouncer.metersPerMinute)), "about 59 minutes", "59 minutes still uses minutes")
    expectEqual(RouteAnnouncer.durationText(Int(61 * RouteAnnouncer.metersPerMinute)), "about 1 hour", "singular for 1 hour, minutes rounded to 5")
}

// Mock speech recognizer that returns prepared results in order.
final class FakeTranscriber: Transcriber {
    var results: [Result<String, Error>]
    private(set) var received: [Data] = []

    init(_ results: [Result<String, Error>]) {
        self.results = results
    }

    func transcribe(wav: Data) async throws -> String {
        received.append(wav)
        return try results.removeFirst().get()
    }
}

func recordingTests(_ fixture: WalkFixture) async throws {
    section("On-device recognition of ESP32 recordings (fake recognizer)")
    let origin = fixture.route.steps[0].start!
    let navigator = LocalNavigator { FakeMaps(place: fixture.place) { _ in fixture.route } }
    _ = try await navigator.updateLocation(origin, accuracy: 5)
    let wav = WAV.wrap(pcm: Data(count: 32_000), sampleRate: 16000, bitsPerSample: 16, channels: 1)
    let transcriber = FakeTranscriber([
        .success("Take me to the Butler Library."),
        .success(""),
        .failure(TranscribeError.notAllowed),
    ])
    var errors: [String] = []

    let found = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(found.map { $0["t"] as? String ?? "" }, ["heard", "dest", "nav"], "destination recognized: heard, destination, first instruction")
    expectEqual(found[0]["text"] as? String, "Take me to the Butler Library.", "the recognized words are sent to the ESP32")
    expectEqual(found[1]["status"] as? String, "ok", "destination found")
    expectEqual(found[1]["trip"] as? String, "L1", "new trip")
    expectEqual(transcriber.received, [wav], "the recording is passed to the recognizer unchanged")

    let silent = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(silent.last?["status"] as? String, "not_understood", "nobody speaks in the recording: not understood")

    let denied = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(denied.last?["status"] as? String, "not_understood", "a recognition error also counts as not understood, so the user is asked to say it again")
    expectEqual(errors, [TranscribeError.notAllowed.localizedDescription], "the error reason goes to the log, only for the failed attempt")

    let still = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(still.last?["trip"] as? String, "L1", "speech that was not understood does not affect the current trip")

    var announcer = RouteAnnouncer()
    let phrases = denied.flatMap { announcer.handle($0) }.map(\.text)
    check(phrases.count == 1 && !containsCJK(phrases[0]), "the \"didn't catch that\" message is one English sentence: \(phrases)")

    section("Recording level")
    expectEqual(WAV.level(pcm16: Data(count: 3200)).peak, 0, "an all-zero recording has level 0")
    var pcm = Data()
    for sample: Int16 in [16384, -16384, 16384, -16384] { pcm.appendLittleEndian(UInt16(bitPattern: sample)) }
    let level = WAV.level(pcm16: pcm)
    check(abs(level.peak - 0.5) < 0.001 && abs(level.rms - 0.5) < 0.001, "half-scale square wave: peak and RMS are both 50%: \(level)")
    var collector = AudioCollector()
    collector.start(["rate": 16000, "bits": 16, "ch": 1, "bytes": pcm.count])
    collector.append(pcm)
    let clip = collector.finish()
    check(abs((clip?.peak ?? 0) - 0.5) < 0.001, "a finished recording includes its level")
}

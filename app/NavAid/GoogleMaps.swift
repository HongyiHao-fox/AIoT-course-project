import Foundation

struct Place {
    let name: String
    let location: LatLng
}

struct RouteStep {
    let maneuver: String
    let instruction: String
    // Additional Google instruction lines, such as "Take the stairs."
    let notes: [String]
    let distanceM: Int
    let start: LatLng?
    let end: LatLng?
    let polyline: [LatLng]
}

struct WalkRoute {
    let distanceM: Int
    let steps: [RouteStep]
}

protocol MapsService {
    func searchPlace(_ query: String, near origin: LatLng) async throws -> Place?
    func walkRoute(from origin: LatLng, to destination: LatLng) async throws -> WalkRoute?
}

struct MapsError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Google Places API (New) and Routes API client.
struct GoogleMapsClient: MapsService {
    static let placesURL = URL(string: "https://places.googleapis.com/v1/places:searchText")!
    static let routesURL = URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!
    static let searchRadiusM = 2000.0

    var apiKey: String
    // Request English directions because spoken navigation is in English; proper street and place names remain unchanged.
    var language = SpeechEngine.language

    func searchPlace(_ query: String, near origin: LatLng) async throws -> Place? {
        let body: [String: Any] = [
            "textQuery": query,
            "languageCode": language,
            "locationBias": ["circle": [
                "center": ["latitude": origin.lat, "longitude": origin.lng],
                "radius": Self.searchRadiusM,
            ]],
        ]
        let fields = "places.displayName,places.location"
        return Self.parsePlace(try await post(Self.placesURL, fieldMask: fields, body: body))
    }

    func walkRoute(from origin: LatLng, to destination: LatLng) async throws -> WalkRoute? {
        let body: [String: Any] = [
            "origin": ["location": ["latLng": ["latitude": origin.lat, "longitude": origin.lng]]],
            "destination": ["location": ["latLng": ["latitude": destination.lat, "longitude": destination.lng]]],
            "travelMode": "WALK",
            "languageCode": language,
        ]
        let fields = [
            "routes.distanceMeters",
            "routes.legs.steps.distanceMeters",
            "routes.legs.steps.navigationInstruction",
            "routes.legs.steps.startLocation",
            "routes.legs.steps.endLocation",
            "routes.legs.steps.polyline.encodedPolyline",
        ].joined(separator: ",")
        return Self.parseRoute(try await post(Self.routesURL, fieldMask: fields, body: body))
    }

    private func post(_ url: URL, fieldMask: String, body: [String: Any]) async throws -> Data {
        guard !apiKey.isEmpty else { throw MapsError(message: "Google API key not set (enter it in Settings)") }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        // Google checks the bundle ID in this header when the key is restricted to the iOS app.
        if let bundleID = Bundle.main.bundleIdentifier {
            request.setValue(bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let reason = (json?["error"] as? [String: Any])?["message"] as? String ?? "Unknown error"
            throw MapsError(message: "Google returned \(code): \(reason)")
        }
        return data
    }

    // Return the first place that has coordinates.
    static func parsePlace(_ data: Data) -> Place? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        for place in json?["places"] as? [[String: Any]] ?? [] {
            guard let location = latLng(place["location"]) else { continue }
            return Place(
                name: (place["displayName"] as? [String: Any])?["text"] as? String ?? "",
                location: location
            )
        }
        return nil
    }

    static func parseRoute(_ data: Data) -> WalkRoute? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let route = (json?["routes"] as? [[String: Any]])?.first,
              let leg = (route["legs"] as? [[String: Any]])?.first else { return nil }
        let steps = (leg["steps"] as? [[String: Any]] ?? []).map { step -> RouteStep in
            let navigation = step["navigationInstruction"] as? [String: Any] ?? [:]
            let lines = (navigation["instructions"] as? String ?? "").split(separator: "\n").map(String.init)
            return RouteStep(
                maneuver: navigation["maneuver"] as? String ?? "",
                instruction: lines.first ?? "",
                notes: Array(lines.dropFirst()),
                distanceM: step["distanceMeters"] as? Int ?? 0,
                start: latLng((step["startLocation"] as? [String: Any])?["latLng"]),
                end: latLng((step["endLocation"] as? [String: Any])?["latLng"]),
                polyline: Geo.decodePolyline((step["polyline"] as? [String: Any])?["encodedPolyline"] as? String ?? "")
            )
        }
        return WalkRoute(
            distanceM: route["distanceMeters"] as? Int ?? 0,
            steps: steps
        )
    }

    private static func latLng(_ value: Any?) -> LatLng? {
        guard let dict = value as? [String: Any],
              let lat = (dict["latitude"] as? NSNumber)?.doubleValue,
              let lng = (dict["longitude"] as? NSNumber)?.doubleValue else { return nil }
        return LatLng(lat: lat, lng: lng)
    }
}

import Foundation

struct Place {
    let name: String
    let address: String
    let placeID: String
    let location: LatLng
}

struct RouteStep {
    let maneuver: String
    let instruction: String
    // Google 指令的第二行起，例如 "走楼梯"
    let notes: [String]
    let distanceM: Int
    let start: LatLng?
    let end: LatLng?
    let polyline: [LatLng]
}

struct WalkRoute {
    let distanceM: Int
    let duration: String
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

// 移植自 voice_recognized/nav_server.py：Places API (New) 和 Routes API
struct GoogleMapsClient: MapsService {
    static let placesURL = URL(string: "https://places.googleapis.com/v1/places:searchText")!
    static let routesURL = URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!
    static let searchRadiusM = 2000.0

    var apiKey: String
    // 导航文字、地点名称的语言
    var language = "zh-CN"

    func searchPlace(_ query: String, near origin: LatLng) async throws -> Place? {
        let body: [String: Any] = [
            "textQuery": query,
            "languageCode": language,
            "locationBias": ["circle": [
                "center": ["latitude": origin.lat, "longitude": origin.lng],
                "radius": Self.searchRadiusM,
            ]],
        ]
        let fields = "places.id,places.displayName,places.formattedAddress,places.location"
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
            "routes.duration",
            "routes.legs.steps.distanceMeters",
            "routes.legs.steps.navigationInstruction",
            "routes.legs.steps.startLocation",
            "routes.legs.steps.endLocation",
            "routes.legs.steps.polyline.encodedPolyline",
        ].joined(separator: ",")
        return Self.parseRoute(try await post(Self.routesURL, fieldMask: fields, body: body))
    }

    private func post(_ url: URL, fieldMask: String, body: [String: Any]) async throws -> Data {
        guard !apiKey.isEmpty else { throw MapsError(message: "还没填 Google API 密钥（设置里填写）") }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        // 密钥在 Google Cloud 里限制为 iOS App 时，Google 用这个请求头核对 bundle ID
        if let bundleID = Bundle.main.bundleIdentifier {
            request.setValue(bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let reason = (json?["error"] as? [String: Any])?["message"] as? String ?? "未知错误"
            throw MapsError(message: "Google 返回 \(code)：\(reason)")
        }
        return data
    }

    // 第一个有坐标的地点
    static func parsePlace(_ data: Data) -> Place? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        for place in json?["places"] as? [[String: Any]] ?? [] {
            guard let location = latLng(place["location"]) else { continue }
            return Place(
                name: (place["displayName"] as? [String: Any])?["text"] as? String ?? "",
                address: place["formattedAddress"] as? String ?? "",
                placeID: place["id"] as? String ?? "",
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
            duration: route["duration"] as? String ?? "",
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

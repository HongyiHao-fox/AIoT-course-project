import Foundation

struct CloudError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CloudClient {
    var baseURL: String
    var token: String

    /// 转发 ESP32 的一条 JSON 消息，返回要发回 ESP32 的消息
    func sendMessage(_ line: Data) async throws -> [[String: Any]] {
        try await post("/api/device/message", body: line, contentType: "application/json")
    }

    /// 转发 ESP32 的录音（WAV），返回要发回 ESP32 的消息
    func sendAudio(wav: Data) async throws -> [[String: Any]] {
        try await post("/api/device/audio", body: wav, contentType: "audio/wav")
    }

    /// 检查云端能不能连上
    func health() async throws -> String {
        let (data, code) = try await request("/api/health", method: "GET", body: nil, contentType: nil)
        guard code == 200 else { throw CloudError(message: "Server returned \(code)") }
        let json = DeviceMessage.decode(data) ?? [:]
        let destination = (json["destination_set"] as? Bool ?? false) ? "Destination set" : "No destination yet"
        return "OK (\(destination))"
    }

    private func post(_ path: String, body: Data, contentType: String) async throws -> [[String: Any]] {
        let (data, code) = try await request(path, method: "POST", body: body, contentType: contentType)
        let json = DeviceMessage.decode(data)
        guard code == 200 else {
            let reason = json?["error"] as? String ?? "Unknown error"
            throw CloudError(message: "Server error \(code): \(reason)")
        }
        return json?["to_device"] as? [[String: Any]] ?? []
    }

    private func request(
        _ path: String,
        method: String,
        body: Data?,
        contentType: String?
    ) async throws -> (Data, Int) {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw CloudError(message: "Enter the server address in Settings first") }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: trimmed + path) else {
            throw CloudError(message: "Invalid server address format: \(base)")
        }
        // 第一次识别语音时服务器要加载模型，给足时间
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-Device-Token") }
        let (data, response): (Data, URLResponse)
        do {
            if let body {
                (data, response) = try await URLSession.shared.upload(for: request, from: body)
            } else {
                (data, response) = try await URLSession.shared.data(for: request)
            }
        } catch let error as URLError where url.scheme == "https" && [
            .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .cannotConnectToHost,
        ].contains(error.code) {
            // 电脑上的测试服务器只支持 http，写成 https 会连不上
            throw CloudError(message: "Can't connect: if the server is on your computer, change https:// to http:// in the address")
        }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

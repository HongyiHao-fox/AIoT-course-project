import Foundation

struct CloudError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 和云端（server/app.py）通信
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
        guard code == 200 else { throw CloudError(message: "服务器返回 \(code)") }
        let json = DeviceMessage.decode(data) ?? [:]
        let destination = (json["destination_set"] as? Bool ?? false) ? "已设置目的地" : "还没有目的地"
        return "正常（\(destination)）"
    }

    private func post(_ path: String, body: Data, contentType: String) async throws -> [[String: Any]] {
        let (data, code) = try await request(path, method: "POST", body: body, contentType: contentType)
        let json = DeviceMessage.decode(data)
        guard code == 200 else {
            let reason = json?["error"] as? String ?? "未知错误"
            throw CloudError(message: "服务器错误 \(code)：\(reason)")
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
        guard !base.isEmpty else { throw CloudError(message: "请先在设置里填写服务器地址") }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: trimmed + path) else {
            throw CloudError(message: "服务器地址格式不对：\(base)")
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
            throw CloudError(message: "连不上：如果服务器在你的电脑上，请把地址里的 https:// 改成 http://")
        }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

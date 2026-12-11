import Foundation

/// 配置：网关地址、token、语言。存在本 App 自己的 UserDefaults 里。
enum Cfg {
    static let kBaseURL = "baseURL"
    static let kToken = "token"
    static let kLanguage = "language"

    /// 默认填用户网关上跑 diction-gw 的地址，可在 App 里改。
    static let defaultBaseURL = "http://192.168.1.253:8080"

    static var baseURL: String {
        let v = UserDefaults.standard.string(forKey: kBaseURL) ?? ""
        return v.isEmpty ? defaultBaseURL : v
    }

    static var token: String { UserDefaults.standard.string(forKey: kToken) ?? "" }

    static var language: String {
        let v = UserDefaults.standard.string(forKey: kLanguage) ?? ""
        return v
    }

    static func save(baseURL: String, token: String, language: String) {
        let d = UserDefaults.standard
        d.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kBaseURL)
        d.set(token.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kToken)
        d.set(language.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kLanguage)
    }
}

/// 极简日志，写到 Documents/log.txt，App 里直接看。
enum Log {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("log.txt")
    }

    static func add(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        let line = "\(df.string(from: Date())) \(message)"
        NSLog("[RecorderFloat] %@", message)
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        text += line + "\n"
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 300 { text = lines.suffix(300).joined(separator: "\n") + "\n" }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func read() -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? "（暂无日志）"
    }

    static func clear() {
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
}

struct SpeechError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 只做一件事：把 wav 发到 <base>/v1/audio/transcriptions，拿回 text。
enum SpeechClient {

    static func transcribe(audioFile: URL, timeout: TimeInterval = 60) async throws -> String {
        guard let root = apiRoot(Cfg.baseURL), let url = URL(string: root + "/audio/transcriptions") else {
            throw SpeechError(message: "网关地址不可用")
        }

        let boundary = "RF-\(UUID().uuidString)"
        var body = Data()

        func field(_ name: String, _ value: String) {
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendString(value + "\r\n")
        }

        if !Cfg.language.isEmpty { field("language", Cfg.language) }
        field("response_format", "json")

        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n")
        body.appendString("Content-Type: audio/wav\r\n\r\n")
        if let audio = try? Data(contentsOf: audioFile) { body.append(audio) }
        body.appendString("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !Cfg.token.isEmpty {
            request.setValue("Bearer \(Cfg.token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SpeechError(message: "没有收到 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            throw SpeechError(message: "网关 \(http.statusCode)：\(String(raw.prefix(160)))")
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let t = obj["text"] as? String { return t }
            if let t = obj["transcript"] as? String { return t }
        }
        let raw = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw SpeechError(message: "网关没返回文字") }
        return raw
    }

    private static func apiRoot(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        while s.hasSuffix("/") { s.removeLast() }
        if let r = s.range(of: "/audio/transcriptions") { s = String(s[..<r.lowerBound]) }
        return s.hasSuffix("/v1") ? s : s + "/v1"
    }
}

private extension Data {
    mutating func appendString(_ text: String) {
        if let d = text.data(using: .utf8) { append(contentsOf: d) }
    }
}
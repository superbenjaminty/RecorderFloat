import Foundation

/// 配置：网关地址、token、语言。存在本 App 自己的 UserDefaults 里。
enum Cfg {
    static let kBaseURL = "baseURL"
    static let kToken = "token"
    static let kLanguage = "language"

    /// 默认填用户网关上跑 diction-gw 的地址，可在 App 里改。
    /// 网关实测在 8080（2026-12-16 复核：8080 返回 diction-gateway，8082 已不再监听）
    static let defaultBaseURL = "http://192.168.1.253:8080"

    static var baseURL: String {
        var v = UserDefaults.standard.string(forKey: kBaseURL) ?? ""
        // 旧版本默认过 8082（网关已改回 8080），自动迁到 8080
        if v.isEmpty || v.contains(":8082") {
            v = defaultBaseURL
            UserDefaults.standard.set(v, forKey: kBaseURL)
        }
        return v
    }

    static var token: String { UserDefaults.standard.string(forKey: kToken) ?? "" }

    static var language: String {
        let v = UserDefaults.standard.string(forKey: kLanguage) ?? ""
        return v
    }

    /// HUD 是 root 进程，读不到 App 的 UserDefaults，
    /// 所以把网关配置同步一份到共享目录，两边都能读。
    static func syncToSharedFile() {
        let dict: [String: String] = [
            "baseURL": baseURL,
            "token": token,
            "language": language,
        ]
        let path = "/var/mobile/Library/Caches/com.recorderfloat.cfg.json"
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static func save(baseURL: String, token: String, language: String) {
        let d = UserDefaults.standard
        d.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kBaseURL)
        d.set(token.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kToken)
        d.set(language.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kLanguage)
    }
}

/// 极简日志：带 no-sandbox 时容器路径可能不可靠，所以优先写 /var/mobile/Library/Caches，
/// 兜底才用 Documents。哪个能写就用哪个，路径显示在界面上。
enum Log {
    private static var cachedPath: String?

    static var activePath: String {
        if let p = cachedPath { return p }
        for candidate in [RFPath.cache("com.recorderfloat.app.log"), RFPath.documents("log.txt")] {
            if RFPath.probeWrite(candidate) {
                cachedPath = candidate
                return candidate
            }
        }
        return "（没有可写位置）"
    }

    static func add(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        let line = "\(df.string(from: Date())) \(message)\n"
        NSLog("[RecorderFloat] %@", message)
        let path = activePath
        guard path != "（没有可写位置）" else { return }
        var text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        text += line
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 400 { text = lines.suffix(400).joined(separator: "\n") }
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func read() -> String {
        let path = activePath
        guard path != "（没有可写位置）" else { return "（没有可写位置）" }
        let t = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        return t.isEmpty ? "（暂无日志）" : t
    }

    static func clear() {
        try? "".write(toFile: activePath, atomically: true, encoding: .utf8)
    }
}

/// 路径工具：no-sandbox 下容器可能不可写，统一走这里
enum RFPath {
    /// 沙盒身份下能写的是自己容器的 Caches；特权身份下容器不可写，退回全局 Caches。
    /// 两个身份各自算各自的，HUD 与 App 可以落在不同目录。
    private static var _cacheRoot: String?

    static var cacheRoot: String {
        if let r = _cacheRoot { return r }
        // 必须是 App 与 HUD 都能写、且是同一个目录：优先全局 Caches，
        // 只有沙盒身份（写不了全局）才退回自己容器的 Caches。
        var candidates: [String] = ["/var/mobile/Library/Caches"]
        if let c = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path,
           !candidates.contains(c) {
            candidates.append(c)
        }
        for c in candidates {
            try? FileManager.default.createDirectory(atPath: c, withIntermediateDirectories: true)
            if probeWrite(c + "/.rfprobe") {
                _cacheRoot = c
                return c
            }
        }
        _cacheRoot = candidates.last!
        return candidates.last!
    }

    static func cache(_ name: String) -> String {
        cacheRoot + "/" + name
    }

    static func documents(_ name: String) -> String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(name).path
    }

    static func probeWrite(_ path: String) -> Bool {
        let marker = path + ".probe"
        do {
            try "x".write(toFile: marker, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(atPath: marker)
            // 已存在的目标文件也要能追加
            if FileManager.default.fileExists(atPath: path) {
                let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                h.closeFile()
            }
            return true
        } catch {
            return false
        }
    }

    /// 录音落盘目录：只挑真正可写的
    static func recordingDir() -> String {
        for dir in [cache("rec"), documents("rec")] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            if probeWrite(dir + "/probe") { return dir }
        }
        return NSTemporaryDirectory()
    }
}

struct SpeechError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 只做一件事：把 wav 发到 <base>/v1/audio/transcriptions，拿回 text。
enum SpeechClient {

    /// 依次尝试几种常见路径，哪个通就用哪个（并把结果记进日志）
    static func transcribe(audioFile: URL, timeout: TimeInterval = 60) async throws -> String {
        guard let root = apiRoot(Cfg.baseURL) else {
            throw SpeechError(message: "网关地址不可用")
        }
        var candidates: [String] = [root + "/v1/audio/transcriptions", root + "/audio/transcriptions"]
        // 同机 8090 是 ASR 本体，网关挂了也能兜底
        if let alt = asrFallback(root) {
            candidates.append(alt + "/v1/audio/transcriptions")
        }

        var lastError = "未知错误"
        for url in candidates {
            do {
                let text = try await post(audioFile: audioFile, fullURL: url, timeout: timeout)
                Log.add("用 \(url) 成功")
                return text
            } catch {
                lastError = error.localizedDescription
                Log.add("\(url) 失败：\(lastError)")
                // 只有"路径不存在/端口不对"才换下一条
                if !(lastError.contains("404") || lastError.contains("403")) { break }
            }
        }
        throw SpeechError(message: lastError)
    }

    /// 探测网关：用 0.3 秒静音 wav 打一遍常见路径，报状态码
    static func probe() async -> String {
        guard let root = apiRoot(Cfg.baseURL) else { return "网关地址不可用" }
        var lines: [String] = ["网关 \(root)"]
        let tmp = URL(fileURLWithPath: RFPath.recordingDir()).appendingPathComponent("probe.wav")
        var data = Data()
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        let bytes = 16000 * 2 / 3
        data.append(contentsOf: Array("RIFF".utf8)); le32(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(1)
        le32(16000); le32(32000); le16(2); le16(16)
        data.append(contentsOf: Array("data".utf8)); le32(bytes)
        data.append(Data(count: bytes))
        try? data.write(to: tmp)

        var targets = ["/v1/audio/transcriptions", "/audio/transcriptions"].map { root + $0 }
        if let alt = asrFallback(root) { targets.append(alt + "/v1/audio/transcriptions") }
        for full in targets {
            guard let url = URL(string: full) else { continue }
            let path = full
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            let boundary = "RF-\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            if !Cfg.token.isEmpty { req.setValue("Bearer \(Cfg.token)", forHTTPHeaderField: "Authorization") }
            var body = Data()
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"file\"; filename=\"probe.wav\"\r\n")
            body.appendString("Content-Type: audio/wav\r\n\r\n")
            body.append(data)
            body.appendString("\r\n--\(boundary)--\r\n")
            req.httpBody = body
            do {
                let (resp, _) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                lines.append("\(path) → \(code)")
            } catch {
                lines.append("\(path) → 连不上 \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 从 http://host:port 推出 http://host:8090
    private static func asrFallback(_ root: String) -> String? {
        guard let u = URL(string: root), let host = u.host, let scheme = u.scheme else { return nil }
        if u.port == 8090 { return nil }
        return "\(scheme)://\(host):8090"
    }

    private static func post(audioFile: URL, fullURL: String, timeout: TimeInterval) async throws -> String {
        guard let url = URL(string: fullURL) else {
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
        // 去掉用户可能自己填的 /v1，路径由 candidates 决定
        while s.hasSuffix("/v1") { s.removeLast(3) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

private extension Data {
    mutating func appendString(_ text: String) {
        if let d = text.data(using: .utf8) { append(contentsOf: d) }
    }
}
/// v6.8：真的连一下本机端口，判断服务是否在听。
/// 只看心跳文件会被"刚死掉的进程残留的最后一拍"骗到，这是 8765 没人听却以为球还活着的根因。
func RFPortOpen(_ port: UInt16, host: String = "127.0.0.1", timeout: TimeInterval = 0.15) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return false }
    defer { close(fd) }

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr(host)

    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

    var a = addr
    let r = withUnsafePointer(to: &a) { p -> Int32 in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
            connect(fd, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if r == 0 { return true }
    if errno != EINPROGRESS { return false }

    var fds = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    let pr = poll(&fds, 1, Int32(timeout * 1000))
    if pr <= 0 { return false }

    var err: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0
}

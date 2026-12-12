import Foundation

/// 极简本地 HTTP 服务：给快捷指令用。
/// 快捷指令是这套系统里唯一能在后台写系统剪贴板的进程，
/// 所以由它来"开始录音 → 轮询 → 取文字 → 复制到剪贴板"。
final class LocalServer {
    static let shared = LocalServer()

    let port: UInt16 = 8765
    /// path -> (Content-Type, body)
    var handler: ((String) -> (String, String))?

    private var listenFD: Int32 = -1
    private var running = false

    func start() {
        guard !running else { return }
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.loop() }
    }

    private func loop() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        listenFD = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        if ok != 0 || listen(fd, 8) != 0 {
            close(fd)
            // 端口被旧实例占着是常态：HUD 起来会清理它们，这里退让重试
            Log.add("本地接口监听失败 port=\(port) bind=\(ok)，2 秒后重试")
            Thread.sleep(forTimeInterval: 2.0)
            guard running else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.loop() }
            return
        }
        Log.add("本地接口就绪 http://127.0.0.1:\(port)")
        while running {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            // 每个连接独立处理：/wait 会长时间挂住，不能拖累后面的 /start
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = recv(client, &buf, buf.count - 1, 0)
        guard n > 0 else { close(client); return }
        let head = String(decoding: buf[0..<n], as: UTF8.self)
        let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        Log.add("接口收到 \(path)")
        let (ctype, body) = self.handler?(path) ?? ("text/plain", "")
        Log.add("接口处理完 \(path)")
        let data = body.data(using: .utf8) ?? Data()
        var resp = "HTTP/1.1 200 OK\r\n"
        resp += "Content-Type: \(ctype); charset=utf-8\r\n"
        resp += "Content-Length: \(data.count)\r\n"
        resp += "Connection: close\r\n\r\n"
        var out = Array(resp.utf8)
        out.append(contentsOf: data)
        out.withUnsafeBufferPointer { p in
            var off = 0
            while off < p.count {
                let w = send(client, p.baseAddress! + off, p.count - off, 0)
                if w <= 0 { break }
                off += w
            }
        }
        close(client)
        Log.add("接口响应已发 \(path)")
    }
}
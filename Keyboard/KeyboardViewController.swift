import UIKit

/// 语音键：只干一件事——说话，转成文字，写进光标处。
///
/// 录音不在键盘里做（键盘扩展没有麦克风权限，Apple QA1872），
/// 交给同一个包里的 root HUD：
///   点「说话」→ GET /start → 再点一下 → GET /stop → GET /kb/wait 取字 → insertText
/// 全程不碰剪贴板，所以不会弹「是否允许粘贴」。
///
/// 布局（总高 106pt，无状态行，状态写在麦克风胶囊里）：
///   ┌──────────┐  ┌─┐┌─┐┌─┐┌─┐
///   │ 🎤 说话   │  │，││。││？││！│
///   └──────────┘  └─┘└─┘└─┘└─┘
///   ┌──┐┌──┐┌────┐┌──┐┌─┐
///   │⌫ ││清空││空格 ││换行││⌄│
///   └──┘└──┘└────┘└──┘└─┘
/// 切换输入法用系统自己画在最左下角的地球键，这里不再重复画。
final class KeyboardViewController: UIInputViewController, UIInputViewAudioFeedback {

    // MARK: - 麦克风状态

    private enum MicState {
        case idle, offline, starting, recording, uploading, inserted, failed, taken, noAccess
    }

    private var micState: MicState = .offline {
        didSet { renderMic() }
    }

    private var pendingText: String = ""
    private var lastInsertAt = Date.distantPast

    /// 失败时的短标题（写进麦克风胶囊）和完整原因（点一下弹出来）
    private var failTitle = ""
    private var failDetail = ""

    private var hudUp = false
    private var recording = false
    private var busy = false
    private var repeatTimer: Timer?
    private let hud = HUDClient()

    private let micButton = UIButton(type: .system)

    var enableInputClicksWhenVisible: Bool { true }

    // MARK: - 生命周期

    override var needsInputModeSwitchKey: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        micState = .offline
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        recording = false
        busy = false
        Task { await probeHUD() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !pendingText.isEmpty, view.window != nil {
            let t = pendingText
            pendingText = ""
            deliver(t)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopRepeat()
        if recording {
            recording = false
            Task { _ = await hud.get("/stop", timeout: 3) }
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        // 自己刚插入的文字也会触发这个回调，别把「已插入」冲掉
        if Date().timeIntervalSince(lastInsertAt) < 1.5 { return }
        switch micState {
        case .recording, .uploading, .starting, .inserted, .noAccess: return
        default: break
        }
        micState = hudUp ? .idle : .offline
    }

    // MARK: - 界面

    private func buildUI() {
        view.backgroundColor = .clear

        let height = view.heightAnchor.constraint(equalToConstant: 106)
        height.priority = UILayoutPriority(999)
        height.isActive = true

        var cfg = UIButton.Configuration.filled()
        cfg.cornerStyle = .capsule
        cfg.imagePadding = 5
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 14, weight: .medium)
            return out
        }
        micButton.configuration = cfg
        micButton.addTarget(self, action: #selector(tappedMic), for: .touchUpInside)
        micButton.translatesAutoresizingMaskIntoConstraints = false

        let punctStack = UIStackView(arrangedSubviews: [
            punctKey("，", alt: "、"),
            punctKey("。", alt: "…"),
            punctKey("？", alt: "；"),
            punctKey("！", alt: "：")
        ])
        punctStack.axis = .horizontal
        punctStack.spacing = 5
        punctStack.distribution = .fillEqually

        let topRow = UIStackView(arrangedSubviews: [micButton, punctStack])
        topRow.axis = .horizontal
        topRow.spacing = 6
        topRow.alignment = .fill
        micButton.widthAnchor.constraint(equalToConstant: 104).isActive = true

        let backspace = plainKey("⌫")
        backspace.addTarget(self, action: #selector(backspaceDown), for: .touchDown)
        backspace.addTarget(self, action: #selector(backspaceUp),
                            for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let clear = plainKey("清空", font: 14)
        clear.addTarget(self, action: #selector(tappedClear), for: .touchUpInside)

        let space = plainKey("空格", font: 14)
        space.addTarget(self, action: #selector(tappedSpace), for: .touchUpInside)

        let ret = plainKey("换行", font: 14)
        ret.addTarget(self, action: #selector(tappedReturn), for: .touchUpInside)

        let dismiss = plainKey("⌄")
        dismiss.addTarget(self, action: #selector(tappedDismiss), for: .touchUpInside)

        let keysStack = UIStackView(arrangedSubviews: [backspace, clear, space, ret, dismiss])
        keysStack.axis = .horizontal
        keysStack.spacing = 4
        keysStack.distribution = .fillProportionally

        backspace.widthAnchor.constraint(equalTo: keysStack.widthAnchor, multiplier: 0.16).isActive = true
        clear.widthAnchor.constraint(equalTo: keysStack.widthAnchor, multiplier: 0.19).isActive = true
        space.widthAnchor.constraint(equalTo: keysStack.widthAnchor, multiplier: 0.33).isActive = true
        ret.widthAnchor.constraint(equalTo: keysStack.widthAnchor, multiplier: 0.18).isActive = true
        dismiss.widthAnchor.constraint(equalTo: keysStack.widthAnchor, multiplier: 0.14).isActive = true

        // v7.6：不再自绘地球。系统键盘已经在屏幕最左下角给了切换键（图上那个大地球），
        // 我们只需要 needsInputModeSwitchKey = true，别再画第二个。
        let bottomRow = UIStackView(arrangedSubviews: [keysStack])
        bottomRow.axis = .horizontal
        bottomRow.spacing = 4
        bottomRow.alignment = .fill

        let stack = UIStackView(arrangedSubviews: [topRow, bottomRow])
        stack.axis = .vertical
        stack.spacing = 6
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        topRow.heightAnchor.constraint(equalToConstant: 44).isActive = true
        bottomRow.heightAnchor.constraint(equalToConstant: 40).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
        ])
    }

    private func renderMic() {
        var cfg = micButton.configuration ?? UIButton.Configuration.filled()
        cfg.cornerStyle = .capsule
        let symbol = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        switch micState {
        case .idle:
            cfg.image = UIImage(systemName: "mic.fill", withConfiguration: symbol)
            cfg.title = "说话"
            cfg.baseBackgroundColor = UIColor(red: 0.20, green: 0.48, blue: 0.96, alpha: 1)
            cfg.baseForegroundColor = .white
        case .offline:
            cfg.image = UIImage(systemName: "mic.slash.fill", withConfiguration: symbol)
            cfg.title = "无服务"
            cfg.baseBackgroundColor = .systemGray3
            cfg.baseForegroundColor = .white
        case .starting:
            cfg.image = UIImage(systemName: "hourglass", withConfiguration: symbol)
            cfg.title = "启动中"
            cfg.baseBackgroundColor = .systemGray
            cfg.baseForegroundColor = .white
        case .recording:
            cfg.image = UIImage(systemName: "stop.fill", withConfiguration: symbol)
            cfg.title = "录音中"
            cfg.baseBackgroundColor = UIColor(red: 0.90, green: 0.23, blue: 0.23, alpha: 1)
            cfg.baseForegroundColor = .white
        case .uploading:
            cfg.image = UIImage(systemName: "hourglass", withConfiguration: symbol)
            cfg.title = "转写中"
            cfg.baseBackgroundColor = .systemGray
            cfg.baseForegroundColor = .white
        case .inserted:
            cfg.image = UIImage(systemName: "checkmark", withConfiguration: symbol)
            cfg.title = "已插入"
            cfg.baseBackgroundColor = UIColor(red: 0.13, green: 0.66, blue: 0.38, alpha: 1)
            cfg.baseForegroundColor = .white
        case .failed:
            cfg.image = UIImage(systemName: "exclamationmark.triangle.fill", withConfiguration: symbol)
            cfg.title = failTitle.isEmpty ? "没成功" : failTitle
            cfg.baseBackgroundColor = UIColor(red: 0.95, green: 0.55, blue: 0.10, alpha: 1)
            cfg.baseForegroundColor = .white
        case .taken:
            cfg.image = UIImage(systemName: "tray.and.arrow.down.fill", withConfiguration: symbol)
            cfg.title = "已取走"
            cfg.baseBackgroundColor = .systemGray3
            cfg.baseForegroundColor = .white
        case .noAccess:
            cfg.image = UIImage(systemName: "lock.fill", withConfiguration: symbol)
            cfg.title = "开完全访问"
            cfg.baseBackgroundColor = UIColor(red: 0.95, green: 0.55, blue: 0.10, alpha: 1)
            cfg.baseForegroundColor = .white
        }
        micButton.configuration = cfg
    }

    // MARK: - 与 HUD 握手

    private func probeHUD() async {
        guard hasFullAccess else {
            micState = .noAccess
            return
        }
        let reply = await hud.get("/ping", timeout: 1.2)
        hudUp = (reply == "recorderfloat")
        if !hudUp {
            failTitle = "无服务"
            failDetail = "连不上本机的语音服务（127.0.0.1:8765）。\n打开一次「语音键盘」App 把服务拉起来就行，手机重启后也需要重新打开。"
        }
        micState = hudUp ? .idle : .offline
    }

    // MARK: - 麦克风

    @objc private func tappedMic() {
        UIDevice.current.playInputClick()
        guard !busy else { return }
        guard hasFullAccess else {
            micState = .noAccess
            return
        }
        // 失败态下点一下先看原因（里面带「重试」），不然用户只看到一个三角感叹号
        if micState == .failed || micState == .taken {
            showFailure()
            return
        }
        if recording {
            Task { await finishRecording() }
        } else {
            Task { await beginRecording() }
        }
    }

    private func beginRecording() async {
        busy = true
        micState = .starting
        let reply = await hud.get("/start", timeout: 4)
        guard reply != nil else {
            busy = false
            hudUp = false
            failTitle = "无服务"
            failDetail = "连不上本机的语音服务（127.0.0.1:8765）。\n打开一次「语音键盘」App 把服务拉起来。"
            micState = .offline
            return
        }
        // /start 只是"我叫了"，真正开没开麦要看 /status 变成 rec
        var confirmed = false
        for _ in 0..<10 {
            if let ph = await hud.get("/status", timeout: 1), ph == "rec" {
                confirmed = true
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        busy = false
        hudUp = true
        if confirmed {
            recording = true
            micState = .recording
        } else {
            recording = false
            failTitle = "开麦失败"
            failDetail = "服务在，但麦克风没打开（多半是权限或上一轮没退干净）。\n点「重试」，还不行就去 App 里重新拉起服务。"
            micState = .failed
            _ = await hud.get("/stop", timeout: 2)
        }
    }

    private func finishRecording() async {
        busy = true
        recording = false
        micState = .uploading
        _ = await hud.get("/stop", timeout: 4)

        let text = await hud.get("/kb/wait", timeout: 30)
        busy = false

        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // 空返回有三种可能，分别说清楚，别再一律「没成功」
            let status = (await hud.get("/status", timeout: 1)) ?? ""
            let detail = ((await hud.get("/last", timeout: 1)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if status.hasPrefix("err") {
                let code = status.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let mapped = failureText(for: code)
                failTitle = mapped.0
                failDetail = detail.isEmpty ? mapped.1 : detail
                micState = .failed
            } else if status == "done" {
                failTitle = "已取走"
                failDetail = "这次的结果被快捷指令那边取走了，这边不再重复插入。"
                micState = .taken
            } else {
                failTitle = "超时"
                failDetail = "网关 30 秒没返回结果，可能网络很慢或网关卡住了。"
                micState = .failed
            }
            return
        }
        deliver(trimmed)
    }

    // MARK: - 失败说明

    /// 网关失败码 → (胶囊短标题, 拿不到原文时的兜底说明)
    private func failureText(for code: String) -> (String, String) {
        switch code {
        case "offline":
            return ("没网", "手机当前没有网络（飞行模式，或 Wi-Fi 和蜂窝都断了）。")
        case "unreach", "dns", "net":
            return ("连不上", "连不上网关 192.168.1.253:8080。\n不在同一个局域网，或者网关那台机器没开机，都是这个结果。")
        case "ats":
            return ("被拦了", "系统 ATS 拦下了这次明文请求（-1022）。地址要换成 HTTPS，或者直接用 IP 访问。")
        case "timeout":
            return ("超时", "请求网关超时。局域网里一般不会，多半是网关那台机器卡住了。")
        case "auth":
            return ("密钥错", "网关要求 API key（401/403）。\n去 App 里把 token 填成网关的 DICTION_GATEWAY_KEY。")
        case "notfound":
            return ("地址错", "网关上没有这个接口（404），检查地址是不是指向了别的服务。")
        case "toobig":
            return ("太大", "录音文件超过网关允许的大小（413）。")
        case "badreq":
            return ("参数错", "网关拒绝了这个请求（422），多半是音频格式不对。")
        case "server":
            return ("网关错", "网关内部出错（5xx），通常是 ASR 那侧挂了或内存不够。")
        case "empty":
            return ("没听到", "网关回了空结果：可能没录到声音，或者这段没识别出内容。")
        case "local":
            return ("本地错", "本地这侧的问题：录音文件没写出来，或者网关地址没配置。")
        default:
            return ("没成功", "未知原因，详细信息在 App 的日志里。")
        }
    }

    private func showFailure() {
        let alert = UIAlertController(title: failTitle.isEmpty ? "没成功" : failTitle,
                                      message: failDetail.isEmpty ? "没有更多信息。" : failDetail,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "重试", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.failTitle = ""
            self.failDetail = ""
            self.micState = self.hudUp ? .idle : .offline
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.tappedMic() }
        })
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    // MARK: - 上屏

    private func deliver(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard view.window != nil else {
            // 键盘刚好被收起，留着等下次弹出再写，别写进不知道哪个框
            pendingText = trimmed
            micState = .inserted
            return
        }

        lastInsertAt = Date()
        textDocumentProxy.insertText(trimmed)
        micState = .inserted
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            if case .inserted = self.micState {
                self.micState = self.hudUp ? .idle : .offline
            }
        }
    }

    // MARK: - 编辑键

    @objc private func backspaceDown() {
        UIDevice.current.playInputClick()
        textDocumentProxy.deleteBackward()
        startRepeat()
    }

    @objc private func backspaceUp() {
        stopRepeat()
    }

    private func startRepeat() {
        stopRepeat()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.textDocumentProxy.hasText {
                self.textDocumentProxy.deleteBackward()
            } else {
                self.stopRepeat()
            }
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    @objc private func tappedClear() {
        UIDevice.current.playInputClick()
        let proxy = textDocumentProxy
        if let after = proxy.documentContextAfterInput, !after.isEmpty {
            proxy.adjustTextPosition(byCharacterOffset: after.count)
        }
        var n = 0
        while proxy.hasText && n < 800 {
            proxy.deleteBackward()
            n += 1
        }
        micState = hudUp ? .idle : .offline
    }

    @objc private func tappedSpace() {
        UIDevice.current.playInputClick()
        textDocumentProxy.insertText(" ")
    }

    @objc private func tappedReturn() {
        UIDevice.current.playInputClick()
        textDocumentProxy.insertText("\n")
    }


    @objc private func tappedDismiss() {
        UIDevice.current.playInputClick()
        dismissKeyboard()
    }

    // MARK: - 造键

    private func plainKey(_ title: String, font: CGFloat = 17) -> UIButton {
        let b = KeyButton(type: .system)
        b.setTitle(title, for: .normal)
        b.setTitleColor(.label, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: font, weight: .regular)
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.titleLabel?.minimumScaleFactor = 0.7
        b.backgroundColor = .tertiarySystemFill
        b.layer.cornerRadius = 7
        b.layer.cornerCurve = .continuous
        return b
    }

    private func punctKey(_ title: String, alt: String) -> UIButton {
        let b = PunctButton(type: .system)
        b.alt = alt
        b.setTitle(title, for: .normal)
        b.setTitleColor(.label, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 18, weight: .regular)
        b.backgroundColor = .tertiarySystemFill
        b.layer.cornerRadius = 7
        b.layer.cornerCurve = .continuous
        let press = UILongPressGestureRecognizer(target: self, action: #selector(punctLongPress(_:)))
        press.minimumPressDuration = 0.35
        b.addGestureRecognizer(press)
        b.addTarget(self, action: #selector(punctTap(_:)), for: .touchUpInside)
        return b
    }

    @objc private func punctTap(_ sender: UIButton) {
        UIDevice.current.playInputClick()
        textDocumentProxy.insertText(sender.title(for: .normal) ?? "")
    }

    @objc private func punctLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let b = g.view as? PunctButton, !b.alt.isEmpty else { return }
        UIDevice.current.playInputClick()
        textDocumentProxy.insertText(b.alt)
    }
}

// MARK: - 按键

private final class KeyButton: UIButton {
    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? .quaternaryLabel : .tertiarySystemFill }
    }
}

/// 标点键：短按打本体，长按打第二层（、…；：）
private final class PunctButton: UIButton {
    var alt: String = ""
    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? .quaternaryLabel : .tertiarySystemFill }
    }
}

// MARK: - HUD 客户端

private struct HUDClient {

    private var base: URL { URL(string: "http://127.0.0.1:8765")! }

    func get(_ path: String, timeout: TimeInterval) async -> String? {
        guard let url = URL(string: path, relativeTo: base) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return nil
        }
    }
}
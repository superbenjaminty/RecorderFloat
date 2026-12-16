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
///   ┌─┐┌──┐┌──┐┌────┐┌──┐┌─┐
///   │🌐││⌫ ││清空││空格 ││换行││⌄│
///   └─┘└──┘└──┘└────┘└──┘└─┘
final class KeyboardViewController: UIInputViewController, UIInputViewAudioFeedback {

    // MARK: - 麦克风状态

    private enum MicState {
        case idle, offline, starting, recording, uploading, inserted, failed, noAccess
    }

    private var micState: MicState = .offline {
        didSet { renderMic() }
    }

    private var pendingText: String = ""
    private var lastInsertAt = Date.distantPast

    private var hudUp = false
    private var recording = false
    private var busy = false
    private var repeatTimer: Timer?
    private var globeLongFired = false
    private let hud = HUDClient()

    private let micButton = UIButton(type: .system)
    private let globeButton = GlobeButton()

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

        globeButton.setTitle("🌐", for: .normal)
        globeButton.titleLabel?.font = .systemFont(ofSize: 16)
        globeButton.backgroundColor = .tertiarySystemFill
        globeButton.layer.cornerRadius = 7
        globeButton.layer.cornerCurve = .continuous
        globeButton.addTarget(self, action: #selector(tappedGlobe), for: .touchUpInside)
        globeButton.onLongPress = { [weak self] event in
            guard let self = self else { return }
            self.globeLongFired = true
            UIDevice.current.playInputClick()
            if let event = event {
                self.handleInputModeList(from: self.globeButton, with: event)
            } else {
                self.advanceToNextInputMode()
            }
        }
        globeButton.translatesAutoresizingMaskIntoConstraints = false
        globeButton.widthAnchor.constraint(equalToConstant: 40).isActive = true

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

        let bottomRow = UIStackView(arrangedSubviews: [globeButton, keysStack])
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
            cfg.title = "连不上"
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
            cfg.title = "没成功"
            cfg.baseBackgroundColor = UIColor(red: 0.95, green: 0.55, blue: 0.10, alpha: 1)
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
        guard !trimmed.isEmpty else {
            // 空返回：没听到 / 网关失败 / 已被快捷指令先取走，统一显示失败
            micState = .failed
            return
        }
        deliver(trimmed)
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

    @objc private func tappedGlobe() {
        UIDevice.current.playInputClick()
        if globeLongFired {
            globeLongFired = false
            return
        }
        advanceToNextInputMode()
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

/// 地球键：短按切下一个，长按弹输入法列表（要拿到原始 UIEvent）
private final class GlobeButton: UIButton {

    var onLongPress: ((UIEvent?) -> Void)?
    private var timer: Timer?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        timer?.invalidate()
        let ev = event
        timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.onLongPress?(ev)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        timer?.invalidate()
        timer = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        timer?.invalidate()
        timer = nil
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
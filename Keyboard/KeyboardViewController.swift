import UIKit

/// 语音键：一个只干"说话转文字"的键盘。
///
/// 录音不在这里做（键盘扩展没有麦克风权限，Apple QA1872），
/// 而是交给同一个 App 里的 root HUD：
///   点麦克风 → GET /start → 再点一下 → GET /stop → GET /wait 取文字 → insertText
/// 全程不碰剪贴板，所以不会弹"是否允许粘贴"。
///
/// 顺带加了几个编辑键：退格（可长按连删）、清空全文、空格、换行、切键盘、收起。
final class KeyboardViewController: UIInputViewController {

    // MARK: - 控件

    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private var keyButtons: [KeyButton] = []

    private var hudUp = false
    private var recording = false
    private var busy = false
    private var repeatTimer: Timer?

    private let hud = HUDClient()

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        recording = false
        busy = false
        setStatus(hudUp ? "就绪，点麦克风说话" : "正在连悬浮球…")
        Task { await probeHUD() }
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
        // 宿主插入/删除文字后不要残留"录音中"之类状态
        if !recording && !busy && hudUp {
            setStatus("就绪，点麦克风说话")
        }
    }

    // MARK: - 界面

    private func buildUI() {
        view.backgroundColor = .clear

        let height = view.heightAnchor.constraint(equalToConstant: 236)
        height.priority = UILayoutPriority(999)
        height.isActive = true

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8
        statusLabel.text = "就绪"

        var micConfig = UIButton.Configuration.filled()
        micConfig.image = UIImage(systemName: "mic.fill",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold))
        micConfig.baseBackgroundColor = .systemBlue
        micConfig.baseForegroundColor = .white
        micConfig.cornerStyle = .capsule
        micButton.configuration = micConfig
        micButton.addTarget(self, action: #selector(tappedMic), for: .touchUpInside)
        micButton.translatesAutoresizingMaskIntoConstraints = false
        micButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 72).isActive = true

        let micRow = UIView()
        micRow.addSubview(micButton)
        NSLayoutConstraint.activate([
            micButton.centerXAnchor.constraint(equalTo: micRow.centerXAnchor),
            micButton.centerYAnchor.constraint(equalTo: micRow.centerYAnchor),
            micButton.topAnchor.constraint(equalTo: micRow.topAnchor, constant: 4),
            micButton.bottomAnchor.constraint(equalTo: micRow.bottomAnchor, constant: -4)
        ])

        let backspace = KeyButton(title: "⌫", hint: "退格", repeatable: true)
        backspace.addTarget(self, action: #selector(backspaceDown), for: .touchDown)
        backspace.addTarget(self, action: #selector(backspaceUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let clear = KeyButton(title: "清空", hint: "删除全部文字")
        clear.addTarget(self, action: #selector(tappedClear), for: .touchUpInside)
        clear.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)

        let space = KeyButton(title: "空格")
        space.addTarget(self, action: #selector(tappedSpace), for: .touchUpInside)

        let ret = KeyButton(title: "换行")
        ret.addTarget(self, action: #selector(tappedReturn), for: .touchUpInside)

        let globe = KeyButton(title: "🌐")
        globe.addTarget(self, action: #selector(tappedGlobe), for: .touchUpInside)

        let dismiss = KeyButton(title: "⌄")
        dismiss.addTarget(self, action: #selector(tappedDismiss), for: .touchUpInside)

        keyButtons = [backspace, clear, space, ret, globe, dismiss]

        let row = UIStackView(arrangedSubviews: keyButtons)
        row.axis = .horizontal
        row.spacing = 6
        row.distribution = .fillProportionally

        // 退格给宽一点，其余均分
        backspace.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.18).isActive = true
        clear.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.18).isActive = true
        space.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.26).isActive = true
        ret.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.15).isActive = true
        globe.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.115).isActive = true
        dismiss.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.115).isActive = true

        let stack = UIStackView(arrangedSubviews: [statusLabel, micRow, row])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
        ])
    }

    // MARK: - 状态

    private func setStatus(_ text: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = text
        }
    }

    private func setMic(recording isOn: Bool, busy isBusy: Bool) {
        DispatchQueue.main.async {
            var c = self.micButton.configuration
            if isBusy {
                c?.image = UIImage(systemName: "hourglass",
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))
                c?.baseBackgroundColor = .systemGray
            } else if isOn {
                c?.image = UIImage(systemName: "stop.fill",
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))
                c?.baseBackgroundColor = .systemRed
            } else {
                c?.image = UIImage(systemName: "mic.fill",
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold))
                c?.baseBackgroundColor = self.hudUp ? .systemBlue : .systemGray
            }
            self.micButton.configuration = c
        }
    }

    // MARK: - 与 HUD 握手

    private func probeHUD() async {
        let reply = await hud.get("/ping", timeout: 1.2)
        let ok = (reply == "recorderfloat")
        hudUp = ok
        setMic(recording: recording, busy: busy)
        setStatus(ok ? "就绪，点麦克风说话"
                     : "连不上悬浮球：先打开「悬浮录音」App")
    }

    // MARK: - 麦克风

    @objc private func tappedMic() {
        guard !busy else { return }
        if recording {
            Task { await finishRecording() }
        } else {
            Task { await beginRecording() }
        }
    }

    private func beginRecording() async {
        busy = true
        setMic(recording: false, busy: true)
        setStatus("启动录音…")

        let reply = await hud.get("/start", timeout: 4)
        busy = false
        if reply == nil {
            hudUp = false
            setMic(recording: false, busy: false)
            setStatus("连不上悬浮球：先打开「悬浮录音」App")
            return
        }
        hudUp = true
        recording = true
        setMic(recording: true, busy: false)
        setStatus("录音中…说完再点一下")
    }

    private func finishRecording() async {
        busy = true
        recording = false
        setMic(recording: false, busy: true)
        setStatus("转写中…")

        _ = await hud.get("/stop", timeout: 4)
        let text = await hud.get("/wait", timeout: 30) ?? ""

        busy = false
        setMic(recording: false, busy: false)

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setStatus("没拿到文字（看球的状态，或回 App 看日志）")
            return
        }
        textDocumentProxy.insertText(trimmed)
        let preview = trimmed.count > 10 ? String(trimmed.prefix(10)) + "…" : trimmed
        setStatus("已插入：\(preview)")
    }

    // MARK: - 编辑键

    @objc private func backspaceDown() {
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
        let proxy = textDocumentProxy
        // 光标先推到末尾，再从后往前全删
        if let after = proxy.documentContextAfterInput, !after.isEmpty {
            proxy.adjustTextPosition(byCharacterOffset: after.count)
        }
        var guardCount = 0
        while proxy.hasText && guardCount < 4000 {
            proxy.deleteBackward()
            guardCount += 1
        }
        setStatus(guardCount > 0 ? "已清空" : "本来就空的")
    }

    @objc private func tappedSpace() {
        textDocumentProxy.insertText(" ")
    }

    @objc private func tappedReturn() {
        textDocumentProxy.insertText("\n")
    }

    @objc private func tappedGlobe() {
        advanceToNextInputMode()
    }

    @objc private func tappedDismiss() {
        dismissKeyboard()
    }
}

// MARK: - 按键

private final class KeyButton: UIButton {

    private let repeatable: Bool

    init(title: String, hint: String = "", repeatable: Bool = false) {
        self.repeatable = repeatable
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        setTitleColor(.label, for: .normal)
        titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.7
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 9
        layer.cornerCurve = .continuous
        heightAnchor.constraint(equalToConstant: 46).isActive = true
        accessibilityHint = hint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHighlighted: Bool {
        didSet {
            backgroundColor = isHighlighted ? .quaternaryLabel : .tertiarySystemFill
        }
    }
}

// MARK: - HUD 客户端

/// 只走本机 127.0.0.1:8765，接口都在 root HUD 里。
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
import SwiftUI
import AVFoundation
import UserNotifications

@main
struct RecorderFloatApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { url in model.handle(url: url) }
        }
    }
}

/// 结果回执：你在别的 App 里，看不到悬浮录音的界面，靠一条横幅告诉你"已经复制好了"。
enum Notifier {
    static func request() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

@MainActor
final class AppModel: ObservableObject {

    @Published var isRecording = false
    @Published var busy = false
    @Published var status = "待机"
    @Published var result = ""
    @Published var elapsed: TimeInterval = 0
    @Published var baseURL = Cfg.baseURL
    @Published var token = Cfg.token
    @Published var language = Cfg.language
    @Published var logText = ""
    /// 停口就结束：不用点任何东西
    @Published var autoStopOnSilence = UserDefaults.standard.object(forKey: "vad") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStopOnSilence, forKey: "vad") }
    }

    let engine = RecorderEngine()
    let pip = PiPHost()

    private var ticker: Timer?

    init() {
        Notifier.request()
        pip.onStopRequested = { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        pip.onResumeRequested = { [weak self] in
            // PiP 上点了播放：如果已经停了，就重新开始
            Task { @MainActor in
                guard let self = self, !self.isRecording, !self.busy else { return }
                self.start()
            }
        }
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    // MARK: - 每 0.1 秒

    private var speechStarted = false
    private var lastVoiceAt = Date()
    private var lastRendered = -1
    private var volumeWatch: NSKeyValueObservation?

    private func tick() {
        guard isRecording else { return }
        let e = engine.elapsed
        elapsed = e

        // 秒数变了才重画一帧，省电
        let bucket = Int(e * 2)
        if bucket != lastRendered {
            lastRendered = bucket
            pip.render(title: "正在录音", detail: Self.clock(e))
        }

        // 电平（0…1，0.35 约等于 -32dB）
        let power = engine.level
        let now = Date()
        if power > 0.35 {
            speechStarted = true
            lastVoiceAt = now
        }

        // 说了话之后，停口 1.3 秒就结束（开头 0.8 秒内不触发，避免刚开口就误停）
        if autoStopOnSilence, speechStarted, e > 0.8,
           now.timeIntervalSince(lastVoiceAt) > 1.3 {
            Log.add("VAD 静音 \(Int(now.timeIntervalSince(lastVoiceAt) * 10) / 10)s，自动结束")
            stop()
            return
        }

        // 保险：超过 90 秒强制结束
        if e > 90 {
            Log.add("超过 90s，强制结束")
            stop()
        }
    }

    /// 音量键当"停止键"：录音时会话是活的，KVO outputVolume 能收到。
    private func watchVolumeKey() {
        let session = AVAudioSession.sharedInstance()
        volumeWatch = session.observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                Log.add("音量键 -> 结束")
                self.stop()
            }
        }
    }

    // MARK: - 生命周期

    func attachPiPView(_ view: SampleBufferView) {
        pip.attach(view)
    }

    func handle(url: URL) {
        Log.add("open url \(url.absoluteString)")
        let host = (url.host ?? "") + url.path
        if host.contains("stop") {
            stop()
        } else {
            start()
        }
    }

    // MARK: - 录音

    func start() {
        guard !isRecording, !busy else { return }
        let session = AVAudioSession.sharedInstance()
        if session.recordPermission == .undetermined {
            session.requestRecordPermission { [weak self] _ in
                Task { @MainActor in self?.start() }
            }
            return
        }
        guard session.recordPermission == .granted else {
            status = "没有麦克风权限，去设置里允许"
            return
        }
        do {
            try engine.start()
            isRecording = true
            busy = false
            elapsed = 0
            speechStarted = false
            lastVoiceAt = Date()
            lastRendered = -1
            watchVolumeKey()
            status = autoStopOnSilence ? "录音中 · 说完自动结束（按音量键也能停）" : "录音中 · 按音量键或点 ✕ 结束"
            result = ""
            pip.start(title: "正在录音")
            Log.add("录音已开始，PiP active=\(pip.isActive)")
        } catch {
            status = "启动失败：\(error.localizedDescription)"
            Log.add("start FAIL \(error.localizedDescription)")
        }
        logText = Log.read()
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        volumeWatch?.invalidate()
        volumeWatch = nil
        let url = engine.stop()
        status = "识别中…"
        busy = true
        logText = Log.read()

        guard let audio = url else {
            busy = false
            status = "没有录音文件"
            pip.stop()
            return
        }

        Task {
            defer {
                busy = false
                try? FileManager.default.removeItem(at: audio)
                logText = Log.read()
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: audio.path),
               let size = (attrs[.size] as? NSNumber)?.intValue, size < 800 {
                status = "录得太短了"
                pip.stop()
                return
            }
            do {
                let text = try await SpeechClient.transcribe(audioFile: audio)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                result = trimmed
                UIPasteboard.general.string = trimmed
                status = "已复制到剪贴板"
                Log.add("stt ok: \(trimmed.prefix(40))")
                Notifier.post("已复制到剪贴板", String(trimmed.prefix(80)))
            } catch {
                status = "识别失败：\(error.localizedDescription)"
                Log.add("stt FAIL \(error.localizedDescription)")
                Notifier.post("识别失败", error.localizedDescription)
            }
            pip.stop()
        }
    }

    func cancel() {
        isRecording = false
        engine.cancel()
        pip.stop()
        status = "已取消"
        logText = Log.read()
    }

    // MARK: - 配置

    func saveConfig() {
        Cfg.save(baseURL: baseURL, token: token, language: language)
        status = "已保存网关设置"
    }

    func refreshLog() {
        logText = Log.read()
    }

    private static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
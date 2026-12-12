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
        ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                self.elapsed = self.engine.elapsed
                self.pip.render(title: "正在录音", detail: Self.clock(self.engine.elapsed))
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
            status = "录音中 · 点悬浮窗的 ⏸ 结束"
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
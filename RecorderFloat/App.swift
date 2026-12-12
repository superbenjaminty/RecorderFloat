import SwiftUI
import UIKit
import AVFoundation
import UserNotifications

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

/// C 侧 main() 在非 HUD 模式下调用这里，进入正常的 App 生命周期
@_cdecl("RFStartAppMain")
public func RFStartAppMain() {
    RecorderFloatApp.main()
}

/// 结果回执：你在别的 App 里，看不到悬浮录音的界面，靠一条横幅告诉你"已经复制好了"。
enum Notifier {
    static let category = "rf.result"
    static let copyAction = "rf.copy"

    static func request() {
        let center = UNUserNotificationCenter.current()
        let copy = UNNotificationAction(identifier: copyAction, title: "复制到剪贴板", options: [.foreground])
        let cat = UNNotificationCategory(identifier: category, actions: [copy],
                                         intentIdentifiers: [], options: [])
        center.setNotificationCategories([cat])
        center.delegate = NotificationDelegate.shared
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String, fullText: String? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = category
        if let t = fullText { content.userInfo = ["text": t] }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

/// 点通知里的"复制到剪贴板"时，系统会把 App 拉到前台 —— 只有这一刻写剪贴板才生效。
/// 写完立刻跳回刚才那个 App，用户只多按一次。
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let text = (content.userInfo["text"] as? String) ?? content.body
        if response.actionIdentifier == Notifier.copyAction || response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let pb = UIPasteboard.general
            let before = pb.changeCount
            pb.string = text
            Log.add("通知复制：\(text.count) 字 changeCount \(before)->\(pb.changeCount) 回读=\(pb.string?.count ?? -1)")
            Notifier.post("已复制", String(text.prefix(30)))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Self.returnToPreviousApp()
            }
        }
        completionHandler()
    }

    /// 用私有接口把用户送回去；拿不到就什么也不做（用户自己划回去）
    static func returnToPreviousApp() {
        let path = "/var/mobile/Library/Caches/com.recorderfloat.front"
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let bid = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bid.isEmpty, bid != "com.recorderfloat.app" else {
            Log.add("没有可返回的 App（front=\(bid)）")
            return
        }
        guard let cls = NSClassFromString("LSApplicationWorkspace") as AnyObject? else {
            Log.add("LSApplicationWorkspace 不可用")
            return
        }
        let selWS = NSSelectorFromString("defaultWorkspace")
        guard cls.responds(to: selWS), let ws = cls.perform(selWS)?.takeUnretainedValue() else {
            Log.add("defaultWorkspace 调用失败")
            return
        }
        let selOpen = NSSelectorFromString("openApplicationWithBundleID:")
        let obj = ws as AnyObject
        guard obj.responds(to: selOpen) else {
            Log.add("openApplicationWithBundleID: 不可用")
            return
        }
        _ = obj.perform(selOpen, with: bid)
        Log.add("尝试跳回 \(bid)")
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
    /// 给快捷指令轮询的状态：idle / rec / busy / done / err
    @Published var phase = "idle"
    /// 麦克风常开：否则 iOS 16 不让在后台开麦，球的"开始"会失败
    @Published var alwaysMic = UserDefaults.standard.object(forKey: "alwaysMic") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(alwaysMic, forKey: "alwaysMic")
            applyMicMode()
        }
    }

    /// 停口就结束：不用点任何东西
    @Published var autoStopOnSilence = UserDefaults.standard.object(forKey: "vad") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStopOnSilence, forKey: "vad") }
    }

    let engine = RecorderEngine()
    let pip = PiPHost()

    private var ticker: Timer?
    private var keepAlive: AVAudioPlayer?
    private var hudWatchdog: Timer?
    private var lastSpawnAt = Date.distantPast
    private var keepAliveRetry: Timer?
    private var cmdToken: Int32 = 0
    @Published var hudOn = false
    /// true=转写完自动 ⌘V 插入（会弹一次"允许粘贴"）；false=只放剪贴板，等你自己长按粘贴
    @Published var autoInject: Bool = UserDefaults.standard.object(forKey: "autoInject") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoInject, forKey: "autoInject")
            writeInjectMode()
        }
    }

    func writeInjectMode() {
        let path = RFPath.cache("com.recorderfloat.injectmode")
        let value = autoInject ? "auto" : "clip"
        do {
            try value.write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o666)
            Log.add("插入模式=\(value)")
        } catch {
            Log.add("写入插入模式失败 \(error.localizedDescription)")
        }
    }

    init() {
        Log.add("App 启动 pid=\(getpid()) uid=\(getuid())")
        AppModel.killStaleInstances()
        Notifier.request()
        // 8765 现在由 HUD（root 进程）自己监听，App 不再抢这个端口
        LocalServer.shared.handler = { [weak self] path in
            guard let self = self else { return ("text/plain", "") }
            return self.route(path)
        }
        Cfg.syncToSharedFile()
        bootHUD()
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
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.applyMicMode()
                self?.bgProbeTimer?.invalidate(); self?.bgProbeTimer = nil
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startBGProbe() }
        }
        applyMicMode()
    }

    // MARK: - 后台剪贴板探针（诊断用）

    private var bgProbeTimer: Timer?
    private var bgProbeCount = 0

    /// 退到后台后每 10 秒写一次剪贴板，用来确认后台到底能不能写
    private func startBGProbe() {
        let pb = UIPasteboard.general
        Log.add("进入后台 changeCount=\(pb.changeCount) items=\(pb.numberOfItems) state=\(UIApplication.shared.applicationState.rawValue)")
        bgProbeTimer?.invalidate()
        bgProbeCount = 0
        // 只是留一行状态，方便对照日志
        _ = bgProbeCount
    }

    private func bgProbeWrite() {
        bgProbeCount += 1
        let pb = UIPasteboard.general
        let before = pb.changeCount
        let marker = "RF-BG-\(bgProbeCount)-\(Int(Date().timeIntervalSince1970))"
        pb.string = marker
        let after = pb.changeCount
        let ok = after != before && after != 0
        Log.add("后台探针#\(bgProbeCount) changeCount \(before)->\(after) items=\(pb.numberOfItems) \(ok ? "写入成功" : "写入没落地")")
    }

    // MARK: - 保活 + 悬浮球

    /// 常驻：静音音频循环，让 App 不被挂起，球随时能叫醒它（不占麦克风，无黄点）
    private func startKeepAlive() {
        let path = RFPath.cache("silence.wav")
        if !FileManager.default.fileExists(atPath: path) || sizeOf(path) < 44 {
            let data = Self.silentWav(seconds: 2)
            try? data.write(to: URL(fileURLWithPath: path))
            chmod(path, 0o666)
        }
        Log.add("保活音频文件 \(FileManager.default.fileExists(atPath: path) ? "就绪" : "写不进去") \(sizeOf(path)) bytes @\(path)")
        if sizeOf(path) < 44 {
            // 文件都造不出来，保活没法做
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            // v6.3：保活只能用 playback。
            // playAndRecord（哪怕带 defaultToSpeaker）会让系统把输出钉在机身喇叭上，
            // A2DP 蓝牙通道直接断掉 —— 这就是"打开 App 声音就不在蓝牙耳机上"的原因。
            // 录音已经搬到 root HUD 自己的进程里，App 这边不需要 playAndRecord 了。
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
            } catch {
                let e = error as NSError
                Log.add("保活会话未能激活 \(e.code)，仍尝试播放")
            }
            let p = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            p.numberOfLoops = -1
            p.volume = 0
            let ok = p.play()
            keepAlive = p
            Log.add("保活音频\(ok ? "启动" : "播放失败")")
            if ok { keepAliveRetry?.invalidate(); keepAliveRetry = nil }
        } catch {
            let e = error as NSError
            Log.add("保活失败 \(e.localizedDescription) [\(e.code)]")
        }
    }

    private func sizeOf(_ path: String) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
    }

    private static func silentWav(seconds: Int) -> Data {
        let rate = 16000, channels = 1, bits = 16
        let frames = rate * seconds
        let dataSize = frames * channels * bits / 8
        var d = Data()
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); le32(36 + dataSize)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(channels)
        le32(rate); le32(rate * channels * bits / 8); le16(channels * bits / 8); le16(bits)
        d.append(contentsOf: Array("data".utf8)); le32(dataSize)
        d.append(Data(count: dataSize))
        return d
    }

    /// v6.8：心跳新鲜 ≠ 活着。重装 App 时旧 HUD 会在"可执行文件被替换"后自尽，
    /// 而那一瞬间心跳文件还是新鲜的，App 会误判"已在运行"不再拉起，
    /// 结果就是 8765 无人监听、其他 App 里快捷指令报"无法连接服务器"。
    /// 判据改成：心跳有效 且 8765 真的能连上。
    private func ensureHUD() {
        let alive = RFHUDIsRunning()
        let portUp = RFPortOpen(8765)
        if alive && portUp {
            hudOn = true
            Log.add("HUD 已在运行且 8765 在听，不重复启动")
            return
        }
        if !alive {
            Log.add("HUD 不在（心跳失效），拉起")
            hudOn = RFStartHUD()
        } else {
            // 心跳新鲜但端口不通：典型的重装竞态，强制换一个新的
            if Date().timeIntervalSince(lastSpawnAt) > 5 {
                lastSpawnAt = Date()
                Log.add("HUD 心跳还在但 8765 不通，强制重启")
                hudOn = RFRestartHUD()
            } else {
                Log.add("HUD 刚拉起不久，等它绑端口，先不重复 spawn")
                hudOn = true
            }
        }
        Log.add("HUD 启动 \(hudOn)")

        // 端口是异步绑上的：2.5 秒后再验一次，仍不通就再来一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            if RFPortOpen(8765) { return }
            guard Date().timeIntervalSince(self.lastSpawnAt) > 5 else { return }
            self.lastSpawnAt = Date()
            Log.add("HUD 2.5 秒后仍未监听 8765，再拉起一次")
            self.hudOn = RFRestartHUD()
        }
    }

    /// 看门狗：球被系统/重装悄悄带走时自己补一个回来
    private func startHUDWatchdog() {
        guard hudWatchdog == nil else { return }
        hudWatchdog = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if RFPortOpen(8765) { return }
            guard Date().timeIntervalSince(self.lastSpawnAt) > 8 else { return }
            self.lastSpawnAt = Date()
            Log.add("看门狗：8765 不通，重新拉起悬浮球")
            self.hudOn = RFRestartHUD()
        }
    }

    /// 拉起 HUD（同一个二进制 + -hud，root persona），并挂上命令监听
    func bootHUD(forceShow: Bool = false) {
        startKeepAlive()
        // 保活没播上（会话被抢/文件异常）就每 8 秒再试一次，直到拿到后台时间
        if keepAlive?.isPlaying != true, keepAliveRetry == nil {
            keepAliveRetry = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self else { return }
                    if self.keepAlive?.isPlaying == true {
                        self.keepAliveRetry?.invalidate()
                        self.keepAliveRetry = nil
                        return
                    }
                    self.startKeepAlive()
                }
            }
        }
        Log.add("IPC 目录 \(RFPath.cacheRoot)")
        writeInjectMode()   // 每次启动把开关状态写给 HUD，免得文件缺失时用错默认值
        ensureHUD()
        startHUDWatchdog()
        // v6.2：球平时是收起的，"重新拉起"这种显式动作要真的把球叫出来
        if forceShow && hudOn {
            RFPostHUDCommand("show")
            Log.add("HUD 命令 show（手动显示悬浮球）")
        }
        if cmdToken == 0 {
            notify_register_dispatch(RFCmdNotify, &cmdToken, DispatchQueue.main) { [weak self] (token: Int32) in
                guard let self = self else { return }
                let cmds = RFReadPendingCommands()
                guard !cmds.isEmpty else { return }
                for raw in cmds {
                    let parts = raw.split(separator: " ")
                    guard let name = parts.first.map(String.init) else { continue }
                    // 带时间戳：App 被挂起醒来后，别再执行几分钟前的旧命令
                    var age: TimeInterval = 0
                    if let last = raw.components(separatedBy: " ").last, let ts = Double(last) {
                        age = Date().timeIntervalSince1970 - ts
                    }
                    if age > 6 {
                        Log.add("丢弃过期命令 \(name)（\(Int(age))s 前）")
                        continue
                    }
                    Log.add("HUD 命令 \(name)")
                    switch name {
                    case "start": if !self.isRecording { self.start() }
                    case "stop": self.stop()
                    case "toggle": if self.isRecording { self.stop() } else { self.start() }
                    case "audio":
                        self.phase = "busy"
                        // 行格式是 "audio <路径> <时间戳>"，路径里不能带上时间戳
                        let comps = raw.components(separatedBy: " ")
                        let path = comps.count > 1 ? comps[1] : ""
                        if path.isEmpty || !FileManager.default.fileExists(atPath: path) {
                            Log.add("audio 命令的文件不存在：\(path)")
                        } else {
                            self.upload(audioPath: path)
                        }
                    default: break
                    }
                }
            }
        }
    }

    /// 自检：一次安装就能把原因定位
    func selfTest() {
        keepAlive?.pause()
        let report = Diagnostics.run()
        // 先在内存里显示，文件写不进去也不影响你看到结果
        logText = report
        status = "自检完成"
        Log.add(report)
        keepAlive?.play()
    }

    /// 网关路径自检
    func probeGateway() {
        Task {
            status = "探测网关中…"
            let report = await SpeechClient.probe()
            logText = report
            Log.add(report)
            status = "探测完成"
        }
    }

    // MARK: - 每 0.1 秒

    private var speechStarted = false
    private var voicedTime: TimeInterval = 0
    private var maxLevel: Float = 0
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

        // 电平（0…1，0.18 约等于 -41dB，正常说话就能过）
        let power = engine.level
        maxLevel = max(maxLevel, power)
        let now = Date()
        if power > 0.18 {
            speechStarted = true
            voicedTime += 0.1
            lastVoiceAt = now
        }

        // 说够 0.6 秒、再停口 2 秒才自动结束：给换气、思考留出余地
        if autoStopOnSilence, speechStarted, voicedTime > 0.6,
           now.timeIntervalSince(lastVoiceAt) > 2.0 {
            Log.add("VAD 停口 \(String(format: "%.1f", now.timeIntervalSince(lastVoiceAt)))s，累计说话 \(String(format: "%.1f", voicedTime))s，峰值 \(String(format: "%.2f", maxLevel))")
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
    private var volumeAtStart: Float = -1

    private func watchVolumeKey() {
        let session = AVAudioSession.sharedInstance()
        volumeAtStart = session.outputVolume
        volumeWatch = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                // 会话刚激活时系统会重报音量，前 1.2 秒的抖动不算用户按键
                guard self.engine.elapsed > 1.2 else { return }
                guard let v = change.newValue, abs(v - self.volumeAtStart) > 0.001 else { return }
                self.volumeAtStart = v
                Log.add("音量键 -> 结束 (vol \(v))")
                self.stop()
            }
        }
    }

    // MARK: - 生命周期

    func attachPiPView(_ view: SampleBufferView) {
        pip.attach(view)
    }

    /// 常开麦克风：前台时先把输入流开起来，之后录音只是写盘，不同后台申请开麦
    func applyMicMode() {
        if alwaysMic {
            if !engine.isPriming {
                let ok = engine.startPriming()
                Log.add("常开麦克风 \(ok ? "已就绪" : "打不开")")
                if ok { keepAlive?.pause() }   // 有麦克风顶着，就不需要静音音轨了
            }
        } else {
            engine.stopPriming()
            if keepAlive?.isPlaying != true { startKeepAlive() }
        }
    }

    func ensureKeepAlive() {
        if keepAlive?.isPlaying != true { startKeepAlive() }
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
        // 录音前先停掉保活音轨，把音频会话让出来（两个 player 抢会话会让 record() 返回 false）
        keepAlive?.pause()
        do {
            try engine.start()
            isRecording = true
            busy = false
            elapsed = 0
            speechStarted = false
            voicedTime = 0
            maxLevel = 0
            lastVoiceAt = Date()
            lastRendered = -1
            watchVolumeKey()
            status = autoStopOnSilence ? "录音中 · 说完自动结束（按音量键也能停）" : "录音中 · 按音量键或点 ✕ 结束"
            result = ""
            RFPostStatus("rec \(Int(Date().timeIntervalSince1970))")
            Log.add("录音已开始，PiP active=\(pip.isActive)")
        } catch {
            let e = error as NSError
            status = "启动失败：\(e.localizedDescription) [\(e.domain)#\(e.code)]"
            RFPostStatus("err 录音启动失败")
            Log.add("start FAIL \(e.domain)#\(e.code) \(e.localizedDescription)")
            let ss = AVAudioSession.sharedInstance()
            Log.add("会话：\(ss.category.rawValue) other=\(ss.isOtherAudioPlaying) perm=\(ss.recordPermission == .granted ? "granted" : "其他")")
            if keepAlive?.isPlaying == false { keepAlive?.play() }
        }
        logText = Log.read()
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        volumeWatch?.invalidate()
        volumeWatch = nil
        let url = engine.stop()
        guard let audio = url else {
            busy = false
            status = "没有录音文件"
            RFPostStatus("err 没有录音文件")
            pip.stop()
            return
        }
        upload(audioPath: audio.path, cleanup: true)
    }

    /// 上传 → 转写 → 写剪贴板。HUD 录的文件也走这里。
    func upload(audioPath: String, cleanup: Bool = true) {
        status = "识别中…"
        busy = true

        // 录音一停就没有音频了，后台 App 会被挂起，所以立刻把静音保活接回来，
        // 再向系统要一段后台时间兜住整个上传。
        if keepAlive?.isPlaying == true {
            // 已经在响
        } else if keepAlive != nil {
            keepAlive?.play()
        } else {
            startKeepAlive()
        }
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "rf-upload") { }
        RFPostStatus("busy")
        logText = Log.read()

        let audio = URL(fileURLWithPath: audioPath)
        Task {
            let t0 = Date()
            defer {
                busy = false
                UIApplication.shared.endBackgroundTask(bgTask)
                if cleanup { try? FileManager.default.removeItem(at: audio) }
                logText = Log.read()
                Log.add("上传流程结束，耗时 \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: audio.path))?[.size] as? NSNumber
            let bytes = size?.intValue ?? 0
            if bytes < 800 {
                status = "录得太短了"
                RFPostStatus("err 录得太短")
                Log.add("放弃上传：\(bytes) bytes")
                pip.stop()
                return
            }
            do {
                Log.add("上传开始 \(bytes) bytes")
                let text = try await SpeechClient.transcribe(audioFile: audio, timeout: 25)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                result = trimmed
                // iOS 只允许前台 App 写通用剪贴板（后台写会被直接拒），
                // 所以这里不再尝试后台写入，改由通知里的"复制到剪贴板"动作在前台完成。
                status = "文字已就绪"
                phase = "done"
                RFPostStatus("idle")
                Log.add("stt ok: \(trimmed.prefix(40))")
                Notifier.post("识别完成", String(trimmed.prefix(60)), fullText: trimmed)
                // 复制由快捷指令完成（它是后台唯一能写剪贴板的进程），通知只作提示
            } catch {
                status = "识别失败：\(error.localizedDescription)"
                phase = "err"
                RFPostStatus("err \(error.localizedDescription)")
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


    /// 强杀悬浮球：App 是普通身份，杀不动 root 进程，
    /// 所以借 root 身份跑一次 `-exit` 子命令（老版本也认这个开关）。
    func killHUD() {
        Log.add("请求结束悬浮球")
        _ = RFKillHUDBySelf()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.hudOn = false
            self.refreshLog()
        }
    }

    // MARK: - 清理残留实例

    /// 老版本死锁后进程会一直占着 8765，新进程永远绑不上。
    /// 残留的 App 进程与当前 App 同 uid，SIGKILL 直接有效；
    /// HUD 是 root，这次 kill 会返回 EPERM，球不受影响。
    @_silgen_name("proc_listallpids")
    private static func c_proc_listallpids(_ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
    @_silgen_name("proc_pidpath")
    private static func c_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32

    static func killStaleInstances() {
        // 注意：重装 App 会换 bundle 容器 UUID，绝对路径天然对不上，
        // 所以按"可执行文件相对路径"匹配，覆盖所有历史安装。
        let selfPid = getpid()
        let guess = c_proc_listallpids(nil, 0)
        guard guess > 0 else { return }
        let capacity = Int(guess) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let n = pids.withUnsafeMutableBytes { raw in
            c_proc_listallpids(raw.baseAddress, Int32(capacity * MemoryLayout<pid_t>.size))
        }
        guard n > 0 else { return }
        var killed: [String] = []
        var buf = [CChar](repeating: 0, count: 4096)
        for i in 0..<Int(n) {
            let p = pids[i]
            if p <= 0 || p == selfPid { continue }
            buf[0] = 0
            let r = buf.withUnsafeMutableBytes { c_proc_pidpath(p, $0.baseAddress, UInt32(4096)) }
            if r <= 0 { continue }
            if !String(cString: buf).hasSuffix("/RecorderFloat.app/RecorderFloat") { continue }
            if kill(p, SIGKILL) == 0 { killed.append(String(p)) }
        }
        if !killed.isEmpty {
            Log.add("清理残留 App 进程 pid=\(killed.joined(separator: " "))")
        }
    }

    // MARK: - 快捷指令用的本地接口

    /// 接口跑在 socket 队列上，UI 状态一律异步回主线程写，避免任何阻塞
    private func setPhase(_ p: String, clearResult: Bool = false) {
        DispatchQueue.main.async {
            self.phase = p
            if clearResult { self.result = "" }
        }
    }

    func route(_ path: String) -> (String, String) {
        let p = path.split(separator: "?").first.map(String.init) ?? path
        switch p {
        case "/start":
            Log.add("route /start 进入")
            let wasRunning = RFHUDIsRunning()
            let hud = wasRunning ? hudOn : RFStartHUD()
            if !wasRunning {
                Log.add("本地接口 /start：HUD 不在，重新拉起 \(hud)")
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                    RFPostHUDCommand("start")
                }
            } else {
                RFPostHUDCommand("start")
            }
            setPhase("rec", clearResult: true)
            Log.add("本地接口 /start 已派发")
            return ("text/plain", "start")
        case "/stop":
            RFPostHUDCommand("stop")
            setPhase("busy")
            Log.add("本地接口 /stop")
            return ("text/plain", "stop")
        case "/wait":
            // 长轮询：挂住这条连接，等转写完成直接把文字返回给快捷指令。
            // 快捷指令侧就只剩「获取 URL 内容 → 拷贝到剪贴板」两步，不用变量、不用循环。
            let deadline = Date().addingTimeInterval(25)
            var text = ""
            while Date() < deadline {
                let snap = DispatchQueue.main.sync { (self.phase, self.result) }
                if snap.0 == "done" {
                    text = snap.1
                    break
                }
                if snap.0.hasPrefix("err") { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            Log.add("接口 /wait 返回 \(text.count) 字")
            return ("text/plain", text)
        case "/status":
            return ("text/plain", phase)
        case "/last":
            return ("text/plain", result)
        case "/ping":
            return ("text/plain", "recorderfloat")
        default:
            return ("text/plain", "recorderfloat ok")
        }
    }

    // MARK: - 前台补写剪贴板

    private var pendingPath: String { RFPath.cache("com.recorderfloat.pending") }

    private func writePending(_ text: String) {
        try? text.write(toFile: pendingPath, atomically: true, encoding: .utf8)
    }

    /// 被拉到前台后：把待复制文本写进剪贴板，然后跳回原来的 App
    private func consumePendingOnForeground() {
        guard let text = try? String(contentsOfFile: pendingPath, encoding: .utf8), !text.isEmpty else {
            Log.add("回到前台：没有待复制文本")
            return
        }
        let pb = UIPasteboard.general
        let before = pb.changeCount
        pb.string = text
        Log.add("前台补写剪贴板 \(text.count) 字 changeCount \(before)->\(pb.changeCount) 回读=\(pb.string?.count ?? -1)")
        try? FileManager.default.removeItem(atPath: pendingPath)
        NotificationDelegate.returnToPreviousApp()
    }

    /// 让 App 自己到前台（TrollStore 特权环境下可行），这样才允许写剪贴板
    private func selfForeground() {
        guard let cls = NSClassFromString("LSApplicationWorkspace") as AnyObject? else {
            Log.add("自动前台：LSApplicationWorkspace 不可用")
            return
        }
        let selWS = NSSelectorFromString("defaultWorkspace")
        guard cls.responds(to: selWS), let ws = cls.perform(selWS)?.takeUnretainedValue() else {
            Log.add("自动前台：defaultWorkspace 失败")
            return
        }
        let selOpen = NSSelectorFromString("openApplicationWithBundleID:")
        let obj = ws as AnyObject
        guard obj.responds(to: selOpen) else {
            Log.add("自动前台：接口不可用")
            return
        }
        _ = obj.perform(selOpen, with: "com.recorderfloat.app")
        Log.add("自动前台：已请求把自己拉到前台")
    }

    // MARK: - 剪贴板子进程

    /// 后台进程自己写系统剪贴板会被拒（changeCount 直接归零），
    /// 所以 spawn 一个只带 application-identifier 的普通身份子进程去写。
    @discardableResult
    func writeClipboardViaHelper(_ text: String) -> Bool {
        // 三种签名变体轮流试，看哪一种能被系统允许 exec、并且写进剪贴板
        var any = false
        for name in ["rfclip_n", "rfclip_p", "rfclip_b"] {
            if spawnClipHelper(name, text) { any = true }
        }
        return any
    }

    @discardableResult
    private func spawnClipHelper(_ name: String, _ text: String) -> Bool {
        let helper = Bundle.main.bundlePath + "/" + name
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            Log.add("\(name) 不存在")
            return false
        }
        let logFD = open(RFPath.cache("com.recorderfloat.app.log"), O_WRONLY | O_CREAT | O_APPEND, 0o644)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        if logFD >= 0 {
            posix_spawn_file_actions_adddup2(&actions, logFD, 1)
            posix_spawn_file_actions_adddup2(&actions, logFD, 2)
        }
        var args: [UnsafeMutablePointer<CChar>?] = [strdup(helper), strdup(text), nil]
        var pid = pid_t()
        let rc = args.withUnsafeBufferPointer { buf in
            posix_spawn(&pid, helper, &actions, nil, buf.baseAddress, environ)
        }
        posix_spawn_file_actions_destroy(&actions)
        if logFD >= 0 { close(logFD) }
        for a in args where a != nil { free(a) }
        guard rc == 0 else {
            Log.add("\(name) 起不来 rc=\(rc)")
            return false
        }
        var st: Int32 = 0
        var waited = 0
        while waited < 40 {
            if waitpid(pid, &st, WNOHANG) == pid { break }
            usleep(100_000)
            waited += 1
        }
        let sig = (st & 0x7f)
        let code = (st >> 8) & 0xff
        Log.add("\(name) 结束 status=\(st) 信号=\(sig) 退出码=\(code) pid=\(pid)")
        return true
    }

    // MARK: - 配置

    func saveConfig() {
        Cfg.save(baseURL: baseURL, token: token, language: language)
        Cfg.syncToSharedFile()
        status = "已保存网关设置"
    }

    /// 前台写一次剪贴板，用来区分"身份问题"还是"后台问题"
    func testClipboardWrite() {
        let pb = UIPasteboard.general
        let before = pb.changeCount
        let probe = "RecorderFloat 剪贴板测试 \(Int(Date().timeIntervalSince1970))"
        pb.string = probe
        let back = pb.string ?? ""
        let msg = "前台写剪贴板：changeCount \(before)->\(pb.changeCount) 回读 \(back.count) 字，一致=\(back == probe)"
        status = back == probe ? "剪贴板前台写入正常" : "剪贴板前台写入失败"
        logText = msg + "\n" + Log.read()
        Log.add(msg)
    }

    /// 诊断：当场读一次系统剪贴板，看别的 App 能不能看到
    func readClipboard() {
        let pb = UIPasteboard.general
        let text = pb.string ?? ""
        let msg = "剪贴板诊断：items=\(pb.numberOfItems) changeCount=\(pb.changeCount) 长度=\(text.count) 内容前 20 字=\(text.prefix(20))"
        status = "剪贴板 \(text.count) 字"
        logText = msg + "\n" + Log.read()
        Log.add(msg)
    }

    func refreshLog() {
        logText = Log.read()
    }

    private static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
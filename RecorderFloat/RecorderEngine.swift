import Foundation
import AVFoundation

/// 录音改用 AVAudioEngine 采集（自检里唯一能拿到数据的路径），
/// 手动写成 16k / 单声道 / 16bit 的 wav，落在可写目录里。
///
/// 两种工作模式：
///  1) 预热模式（priming）：App 在前台时就把输入流打开并一直跑着，缓冲直接丢掉。
///     这样"开始录音"只是开始写盘，不需要在后台启动麦克风——iOS 16 会拒绝后台开麦
///     （setCategory 报 -!int 560557684，engine.start 报 561145187 -!rec）。
///     代价是状态栏麦克风指示常亮。
///  2) 即开即录：没有预热时，落盘前先启动引擎（只在 App 前台可用）。
final class RecorderEngine {

    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var handle: FileHandle?
    private var dataBytes = 0
    private var lastLevel: Float = 0
    private var loggedFirst = false
    private var tapInstalled = false
    private var writing = false

    private(set) var startedAt: Date?
    private(set) var fileURL: URL?

    var isRecording: Bool { writing && handle != nil }
    /// 麦克风常开中（预热）
    var isPriming: Bool { engine.isRunning && tapInstalled }

    var elapsed: TimeInterval {
        guard let s = startedAt else { return 0 }
        return Date().timeIntervalSince(s)
    }

    /// 0…1，给"说完自动停"用
    var level: Float { lastLevel }

    private static var targetFormat: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                      channels: 1, interleaved: true)!
    }

    /// 会话策略：整个 App 生命周期都用 playAndRecord 并保持 active。
    /// 原因：在后台（球被点的时候）把 playback 切成 playAndRecord 会被系统拒绝（-!int / 560557684），
    /// 所以类别提前定好、只在需要时启停引擎，绝不在后台改类别。
    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        if s.category == .playAndRecord {
            try s.setActive(true, options: [])
            Log.add("session 复用 playAndRecord（保持 active）")
            return
        }
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        do {
            try s.setCategory(.playAndRecord, mode: .default,
                              options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try s.setActive(true, options: [])
            Log.add("session playAndRecord/default ok")
        } catch {
            let e = error as NSError
            Log.add("session FAIL \(e.domain)#\(e.code)，退回 record")
            try s.setCategory(.record, mode: .default, options: [])
            try s.setActive(true, options: [])
        }
    }

    /// 硬复位：会话被系统踢了（-!int / -!act）时用一次
    func hardResetSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        do {
            try s.setCategory(.playAndRecord, mode: .default,
                              options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try s.setActive(true, options: [])
            Log.add("session 硬复位 ok")
        } catch {
            let e = error as NSError
            Log.add("session 硬复位失败 \(e.code)")
        }
    }

    // MARK: - 预热（麦克常开，缓冲丢弃）

    @discardableResult
    func startPriming() -> Bool {
        if isPriming { return true }
        do {
            try configureSession()
        } catch {
            let e = error as NSError
            Log.add("预热失败：会话 \(e.code)")
            return false
        }

        let input = engine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            Log.add("预热失败：没有输入格式")
            return false
        }
        guard let conv = AVAudioConverter(from: inFormat, to: Self.targetFormat) else {
            Log.add("预热失败：转换器建不起来")
            return false
        }
        converter = conv

        if !tapInstalled {
            input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
                self?.consume(buffer)
            }
            tapInstalled = true
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            let e = error as NSError
            Log.add("engine.start FAIL \(e.domain)#\(e.code)（预热）")
            input.removeTap(onBus: 0)
            tapInstalled = false
            return false
        }
        Log.add("麦克风预热开始 \(Int(inFormat.sampleRate))Hz/\(inFormat.channelCount)ch（缓冲丢弃，麦克常开）")
        return true
    }

    /// 关掉预热，把麦克风还给系统
    func stopPriming() {
        guard isPriming else { return }
        if writing { _ = finishWriting() }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        engine.stop()
        converter = nil
        Log.add("麦克风预热结束")
    }

    /// 从后台开麦失败的真正原因还没定论：可能被系统禁，也可能被 mixWithOthers 卡住。
    /// 这里把四种配置挨个试一遍，哪个能起来就记进日志并沿用它。
    @discardableResult
    func startWithMatrix() -> Bool {
        typealias Combo = (AVAudioSession.Category, AVAudioSession.CategoryOptions, String)
        let combos: [Combo] = [
            (.playAndRecord, [.defaultToSpeaker], "playAndRecord+speaker"),
            (.playAndRecord, [], "playAndRecord"),
            (.record, [], "record"),
            (.playAndRecord, [.mixWithOthers, .defaultToSpeaker], "playAndRecord+mix"),
            (.playAndRecord, [.mixWithOthers, .defaultToSpeaker, .allowBluetooth], "playAndRecord+mix+bt"),
        ]
        let s = AVAudioSession.sharedInstance()
        for (cat, opt, name) in combos {
            engine = AVAudioEngine()
            tapInstalled = false
            converter = nil
            try? s.setActive(false, options: .notifyOthersOnDeactivation)
            do {
                try s.setCategory(cat, mode: .default, options: opt)
                try s.setActive(true, options: [])
            } catch {
                let e = error as NSError
                Log.add("配置 \(name)：设会话失败 \(e.code)")
                continue
            }
            let input = engine.inputNode
            let fmt = input.inputFormat(forBus: 0)
            guard fmt.sampleRate > 0 else {
                Log.add("配置 \(name)：没有输入格式")
                continue
            }
            guard let conv = AVAudioConverter(from: fmt, to: Self.targetFormat) else {
                Log.add("配置 \(name)：转换器建不起来")
                continue
            }
            converter = conv
            input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buffer, _ in
                self?.consume(buffer)
            }
            tapInstalled = true
            engine.prepare()
            do {
                try engine.start()
                Log.add("可用配置：\(name)（\(Int(fmt.sampleRate))Hz/\(fmt.channelCount)ch）")
                return true
            } catch {
                let e = error as NSError
                Log.add("配置 \(name)：start 失败 \(e.code)")
                input.removeTap(onBus: 0)
                tapInstalled = false
                engine.stop()
            }
        }
        Log.add("四种会话配置全部起不来麦克风")
        return false
    }

    // MARK: - 录音

    /// 预热中就直接开始写盘；没预热就现开引擎
    func start() throws {
        if isRecording { return }
        if !isPriming {
            guard startWithMatrix() else {
                throw SpeechError(message: "所有会话配置都起不来麦克风")
            }
        }

        let dir = URL(fileURLWithPath: RFPath.recordingDir(), isDirectory: true)
        let url = dir.appendingPathComponent("rec-\(UUID().uuidString).wav")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else {
            throw SpeechError(message: "建不了录音文件（目录不可写）")
        }
        handle = fh
        fileURL = url
        dataBytes = 0
        try fh.write(contentsOf: Self.wavHeader(dataBytes: 0))
        writing = true
        startedAt = Date()
        Log.add("RECORD 开始 \(url.lastPathComponent)")
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        guard writing else { return }   // 预热阶段直接丢掉，省电

        // 电平
        if let ch = buffer.floatChannelData?[0] {
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let rms = n > 0 ? sqrt(sum / Float(n)) : 0
            let db = 20 * log10(max(rms, 1e-7))
            lastLevel = max(0, min(1, (db + 50) / 50))
        }

        guard let conv = converter else { return }
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { return }

        var fed = false
        var error: NSError?
        let status = conv.convert(to: out, error: &error) { _, s in
            if fed {
                s.pointee = .noDataNow
                return nil
            }
            fed = true
            s.pointee = .haveData
            return buffer
        }
        if let error = error {
            Log.add("转换失败 \(error.code)")
            return
        }
        if !loggedFirst {
            loggedFirst = true
            Log.add("首帧转换 out=\(out.frameLength) in=\(buffer.frameLength) status=\(status.rawValue)")
        }
        guard out.frameLength > 0, let ch = out.int16ChannelData?[0] else { return }

        let bytes = Int(out.frameLength) * 2
        let data = Data(bytes: ch, count: bytes)
        handle?.write(data)
        dataBytes += bytes
    }

    /// 结束写盘，但预热继续（麦克风不关）
    @discardableResult
    func finishWriting() -> URL? {
        guard let fh = handle else { return nil }
        writing = false

        if fileURL != nil {
            try? fh.seek(toOffset: 0)
            try? fh.write(contentsOf: Self.wavHeader(dataBytes: dataBytes))
        }
        try? fh.close()
        handle = nil
        lastLevel = 0
        startedAt = nil

        let url = fileURL
        fileURL = nil
        Log.add("RECORD 结束 \(url?.lastPathComponent ?? "-") \(dataBytes) bytes")
        return url
    }

    /// 兼容旧调用：结束写盘（预热开着就保持麦克风）
    @discardableResult
    func stop() -> URL? {
        finishWriting()
    }

    func cancel() {
        if let url = stop() { try? FileManager.default.removeItem(at: url) }
    }

    /// 44 字节的 wav 头
    private static func wavHeader(dataBytes: Int) -> Data {
        var d = Data()
        func le32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func le16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); le32(36 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(1)
        le32(16000); le32(16000 * 2); le16(2); le16(16)
        d.append(contentsOf: Array("data".utf8)); le32(dataBytes)
        return d
    }
}
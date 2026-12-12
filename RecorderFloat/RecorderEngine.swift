import Foundation
import AVFoundation

/// 录音改用 AVAudioEngine 采集（自检里唯一能拿到数据的路径），
/// 手动写成 16k / 单声道 / 16bit 的 wav，落在可写目录里。
/// 原来用 AVAudioRecorder，在容器不可写的环境下 record() 直接返回 false。
final class RecorderEngine {

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var handle: FileHandle?
    private var dataBytes = 0
    private var lastLevel: Float = 0
    private var loggedFirst = false

    private(set) var startedAt: Date?
    private(set) var fileURL: URL?

    var isRecording: Bool { engine.isRunning && handle != nil }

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
            if !s.isActive {
                try s.setActive(true)
                Log.add("session 复用 playAndRecord，重新激活")
            } else {
                Log.add("session 复用 playAndRecord（已激活）")
            }
            return
        }
        // 只在还没切过去的时候切，且先释放旧会话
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

    func start() throws {
        if isRecording { return }
        try configureSession()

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

        let input = engine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            throw SpeechError(message: "没有可用的录音输入格式")
        }
        guard let conv = AVAudioConverter(from: inFormat, to: Self.targetFormat) else {
            throw SpeechError(message: "音频格式转换初始化失败")
        }
        converter = conv
        Log.add("采集格式 \(Int(inFormat.sampleRate))Hz/\(inFormat.channelCount)ch → 16k mono")

        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            self?.consume(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            fh.closeFile()
            handle = nil
            let e = error as NSError
            Log.add("engine.start FAIL \(e.domain)#\(e.code)")
            throw SpeechError(message: "音频引擎启动失败 \(e.code)")
        }

        startedAt = Date()
        Log.add("RECORD 开始 \(url.lastPathComponent)")
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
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

    @discardableResult
    func stop() -> URL? {
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        guard let fh = handle else { return nil }

        // 回填 wav 头里的两个尺寸
        if fileURL != nil {
            try? fh.seek(toOffset: 0)
            try? fh.write(contentsOf: Self.wavHeader(dataBytes: dataBytes))
        }
        try? fh.close()
        handle = nil
        converter = nil
        lastLevel = 0
        startedAt = nil

        let url = fileURL
        fileURL = nil
        Log.add("RECORD 结束 \(url?.lastPathComponent ?? "-") \(dataBytes) bytes")
        return url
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
import Foundation
import AVFoundation

/// 录音：会话用 playAndRecord + default（**不用** voiceChat，避免变成通话特征），
/// 录制 16k / 单声道 / 16bit 的 wav，正好是网关最省事的格式。
final class RecorderEngine {

    private var recorder: AVAudioRecorder?
    private(set) var startedAt: Date?
    private(set) var fileURL: URL?

    var isRecording: Bool { recorder?.isRecording ?? false }

    var elapsed: TimeInterval {
        guard let s = startedAt else { return 0 }
        return Date().timeIntervalSince(s)
    }

    private var tmpDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rec", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// PiP 需要一条播放态会话才能维持悬浮窗，录音又需要输入，
    /// 所以选 playAndRecord；模式坚持 default，不碰 voiceChat / VPIO。
    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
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

    private var settings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
    }

    func start() throws {
        if isRecording { return }
        try configureSession()

        let url = tmpDir.appendingPathComponent("rec-\(UUID().uuidString).wav")
        let r = try AVAudioRecorder(url: url, settings: settings)
        r.isMeteringEnabled = true
        guard r.record() else {
            Log.add("record() 返回 false")
            throw SpeechError(message: "录音启动失败")
        }
        recorder = r
        fileURL = url
        startedAt = Date()
        Log.add("RECORD 开始 \(url.lastPathComponent)")
    }

    /// 当前输入电平（dB，-160…0）。用来判断"说完了没有"。
    func level() -> Float {
        guard let r = recorder, r.isRecording else { return -160 }
        r.updateMeters()
        return r.averagePower(forChannel: 0)
    }

    @discardableResult
    func stop() -> URL? {
        guard let r = recorder else { return nil }
        r.stop()
        recorder = nil
        startedAt = nil
        let url = fileURL
        fileURL = nil
        Log.add("RECORD 结束 \(url?.lastPathComponent ?? "-")")
        return url
    }

    func cancel() {
        let url = stop()
        if let url = url { try? FileManager.default.removeItem(at: url) }
    }

    var level: Float {
        guard let r = recorder, r.isRecording else { return 0 }
        r.updateMeters()
        let p = r.averagePower(forChannel: 0)
        return max(0, min(1, (p + 50) / 50))
    }
}
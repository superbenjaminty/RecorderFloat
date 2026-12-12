//
//  Diagnostics.swift
//  悬浮录音 · 自检：把"为什么不给录音"一次问清楚
//

import Foundation
import AVFoundation
import SQLite3

enum Diagnostics {

    static func run() -> String {
        var lines: [String] = []
        let s = AVAudioSession.sharedInstance()

        lines.append("=== 环境 ===")
        lines.append("bundle=\(Bundle.main.bundleIdentifier ?? "-") uid=\(getuid()) euid=\(geteuid())")
        lines.append("perm=\(permText(s.recordPermission)) inputAvailable=\(s.isInputAvailable)")
        lines.append("cat=\(s.category.rawValue) mode=\(s.mode.rawValue) other=\(s.isOtherAudioPlaying)")
        lines.append("route.in=\(s.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","))")

        lines.append("log=\(Log.activePath)")
        lines.append("rec=\(RFPath.recordingDir())")
        lines.append("docs=\(RFPath.documents("")) writable=\(RFPath.probeWrite(RFPath.documents("probe")))")
        lines.append("cache=\(RFPath.cache("")) writable=\(RFPath.probeWrite(RFPath.cache("probe")))")

        lines.append("=== TCC 数据库 ===")
        lines.append(tccRow())

        lines.append("=== 逐种会话配置试录 ===")
        lines.append(attempt("playAndRecord/default", category: .playAndRecord, mode: .default,
                             options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth]))
        lines.append(attempt("record/default", category: .record, mode: .default, options: []))
        lines.append(attempt("record/measurement", category: .record, mode: .measurement, options: []))
        lines.append(attempt("playAndRecord/measurement", category: .playAndRecord, mode: .measurement,
                             options: [.defaultToSpeaker]))

        lines.append("=== AVAudioEngine 采集 ===")
        lines.append(engineProbe())

        // v6.3：诊断会抢占音频会话，跑完必须还给 playback，否则蓝牙 A2DP 回不来
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? s.setActive(true)
        lines.append("route.out=\(s.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))")

        return lines.joined(separator: "\n")
    }

    private static func permText(_ p: AVAudioSession.RecordPermission) -> String {
        switch p {
        case .granted: return "granted"
        case .denied: return "denied"
        case .undetermined: return "undetermined"
        @unknown default: return "unknown"
        }
    }

    private static func attempt(_ name: String, category: AVAudioSession.Category,
                                mode: AVAudioSession.Mode,
                                options: AVAudioSession.CategoryOptions) -> String {
        let s = AVAudioSession.sharedInstance()
        var note = ""
        do {
            try s.setCategory(category, mode: mode, options: options)
            try s.setActive(true)
        } catch {
            let e = error as NSError
            return "\(name): 会话失败 \(e.domain)#\(e.code)"
        }

        let url = URL(fileURLWithPath: RFPath.recordingDir()).appendingPathComponent("probe.wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        do {
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.isMeteringEnabled = true
            let ok = r.record()
            if ok {
                Thread.sleep(forTimeInterval: 0.3)
                r.updateMeters()
                let peak = r.peakPower(forChannel: 0)
                r.stop()
                note = "OK peak=\(Int(peak))dB"
            } else {
                note = "record()=false input=\(s.isInputAvailable)"
            }
        } catch {
            let e = error as NSError
            note = "创建失败 \(e.domain)#\(e.code)"
        }
        return "\(name): \(note)"
    }

    /// 完全不走 AVAudioRecorder 的另一条采集路径，用来判断是"整体禁麦"还是"AVAudioRecorder 这条路被挡"
    private static func engineProbe() -> String {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let fmt = input.inputFormat(forBus: 0)
        var frames: AVAudioFrameCount = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in
            frames += buf.frameLength
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default,
                                                            options: [.mixWithOthers, .defaultToSpeaker])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
        } catch {
            let e = error as NSError
            input.removeTap(onBus: 0)
            return "启动失败 \(e.domain)#\(e.code) fmt=\(fmt)"
        }
        Thread.sleep(forTimeInterval: 0.5)
        engine.stop()
        input.removeTap(onBus: 0)
        return frames > 0 ? "OK 收到 \(frames) 帧" : "启动成功但 0 帧（被静音或设备无输入）"
    }

    /// 看系统里到底有没有我们的麦克风授权记录
    private static func tccRow() -> String {
        let path = "/var/mobile/Library/TCC/TCC.db"
        guard FileManager.default.isReadableFile(atPath: path) else {
            return "读不到 \(path)（权限不足，属正常）"
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = db else {
            return "打不开数据库"
        }
        defer { sqlite3_close(db) }

        let sql = "SELECT client, auth_value, auth_reason FROM access WHERE service='kTCCServiceMicrophone'"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return "查询失败（表结构可能变了）"
        }
        defer { sqlite3_finalize(stmt) }

        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let client = String(cString: sqlite3_column_text(stmt, 0))
            let value = sqlite3_column_int(stmt, 1)
            let reason = sqlite3_column_int(stmt, 2)
            out.append("\(client)=\(value)(reason \(reason))")
        }
        if out.isEmpty { return "没有任何麦克风授权记录" }
        return out.joined(separator: " | ")
    }
}
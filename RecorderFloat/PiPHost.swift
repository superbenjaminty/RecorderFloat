import UIKit
import AVKit
import AVFoundation
import CoreMedia

/// 用来承载 PiP 画面的视图：layer 直接就是 AVSampleBufferDisplayLayer。
final class SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var sampleLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// iOS 上唯一能浮在别的 App 之上的"悬浮窗"就是画中画（PiP）。
/// 这里用 sampleBufferDisplayLayer 做内容源，所以画面完全由我们自己画。
/// 交互只能用系统自带的播放/暂停键：按一下 = 结束录音。
final class PiPHost: NSObject {

    private weak var hostView: SampleBufferView?
    private var controller: AVPictureInPictureController?
    private var renderTimer: Timer?
    private var paused = false

    /// 用户点了 PiP 上的暂停键
    var onStopRequested: (() -> Void)?
    /// 用户在 PiP 上点了播放键（理论上不会发生，留着兜底）
    var onResumeRequested: (() -> Void)?

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func attach(_ view: SampleBufferView) {
        hostView = view
        view.backgroundColor = .clear
        view.sampleLayer.videoGravity = .resizeAspect
        view.sampleLayer.backgroundColor = UIColor.black.cgColor
    }

    // MARK: - 开关

    func start(title: String = "正在录音") {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            Log.add("PiP：设备不支持")
            return
        }
        guard let view = hostView else {
            Log.add("PiP：没有宿主视图")
            return
        }
        if controller == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: view.sampleLayer,
                playbackDelegate: self)
            let c = AVPictureInPictureController(contentSource: source)
            c.delegate = self
            c.canStartPictureInPictureAutomaticallyFromInline = true
            controller = c
            Log.add("PiP：controller 已创建")
        }
        paused = false
        render(title: title)
        startRendering(title: title)
        attemptStart(0)
    }

    private func attemptStart(_ attempt: Int) {
        guard let c = controller else { return }
        if c.isPictureInPictureActive { return }
        if c.isPictureInPicturePossible {
            c.startPictureInPicture()
            Log.add("PiP：startPictureInPicture 已调用")
            return
        }
        if attempt >= 8 {
            Log.add("PiP：isPictureInPicturePossible 一直为 false，起不来")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.attemptStart(attempt + 1)
        }
    }

    func stop() {
        renderTimer?.invalidate()
        renderTimer = nil
        controller?.stopPictureInPicture()
        controller = nil
        Log.add("PiP：已关闭")
    }

    // MARK: - 画面

    private func startRendering(title: String) {
        renderTimer?.invalidate()
        renderTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.render(title: title)
        }
    }

    /// 每秒画一帧：红点 + 标题 + 提示。可以带计时，但 PiP 窗口很小，先给最关键的信息。
    func render(title: String, detail: String? = nil) {
        guard let buffer = makeFrame(title: title, detail: detail) else { return }
        enqueue(buffer)
    }

    private func makeFrame(title: String, detail: String?) -> CVPixelBuffer? {
        let w = 480, h = 270
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let buffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                  width: w, height: h,
                                  bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }

        ctx.setFillColor(UIColor(white: 0.08, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // UIKit 的绘制坐标系是左上原点，翻转一下
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)

        let dot = CGRect(x: 26, y: 30, width: 16, height: 16)
        UIColor.systemRed.setFill()
        UIBezierPath(ovalIn: dot).fill()

        (title as NSString).draw(at: CGPoint(x: 54, y: 20), withAttributes: [
            .font: UIFont.boldSystemFont(ofSize: 30),
            .foregroundColor: UIColor.white
        ])

        let sub = detail ?? "点 ⏸ 结束并转写"
        (sub as NSString).draw(at: CGPoint(x: 26, y: 78), withAttributes: [
            .font: UIFont.systemFont(ofSize: 22),
            .foregroundColor: UIColor(white: 0.85, alpha: 1)
        ])

        UIGraphicsPopContext()
        return buffer
    }

    private func enqueue(_ imageBuffer: CVPixelBuffer) {
        guard let layer = hostView?.sampleLayer else { return }
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: imageBuffer,
                                                     formatDescriptionOut: &format)
        guard let fmt = format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                 imageBuffer: imageBuffer,
                                                 formatDescription: fmt,
                                                 sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let s = sample else { return }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(s)
    }
}

// MARK: - 系统 PiP 回调

extension PiPHost: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Log.add("PiP：悬浮窗已出现")
        render(title: "正在录音")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Log.add("PiP：悬浮窗已消失")
    }
}

extension PiPHost: AVPictureInPictureSampleBufferPlaybackDelegate {

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {
        Log.add("PiP：setPlaying=\(playing)")
        if playing {
            paused = false
            onResumeRequested?()
        } else {
            paused = true
            render(title: "正在结束…", detail: "上传中")
            onStopRequested?()
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        // 直播语义：不给进度条，只留播放/暂停键
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        paused
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Log.add("PiP：render \(newRenderSize.width)x\(newRenderSize.height)")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
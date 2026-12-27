import PeaceDeskLink
import PeaceDeskMedia
import os
import ScreenCaptureKit

/// 一条系统采集流，画面和声音共用。只做系统调用，断了怎么办由外面决定。
///
/// 系统的接口偶尔会卡住，或者永远不应答。每条流有自己的 `control` 队列，卡住的只是它自己，外面丢掉它就能往前走。
///
/// `@unchecked Sendable`：`stream`、`filter`、`display`、`isStarting`、`isClosed` 只在 `control` 上读写，别的建好后不变。
final class SystemCaptureStream: NSObject, ScreenStream, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let log = Logger(subsystem: "peacedesk", category: "capture")

    private let type: SCStreamOutputType
    private let queue: DispatchQueue
    private let excluded: @Sendable () -> Set<CGWindowID>
    private let onSample: @Sendable (CMSampleBuffer) -> Void
    private let onFailure: @Sendable (CaptureFailure) -> Void

    private let control = DispatchQueue(label: "peacedesk.capture.control", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var stream: SCStream?
    private var filter: SCContentFilter?
    private var display: CGDirectDisplayID?
    private var isStarting = false
    private var isClosed = false

    /// 找窗口的次数，隔 0.1 秒一次。屏幕增减时，黑窗口换了新的，名单晚一点才到。
    private static let tries = 10

    /// 两个回调都在 `queue` 上。
    /// - Parameter excluded: 画面里不要的窗口，每次开始时现问。
    init(type: SCStreamOutputType, queue: DispatchQueue, excluded: @escaping @Sendable () -> Set<CGWindowID> = { [] },
         onSample: @escaping @Sendable (CMSampleBuffer) -> Void, onFailure: @escaping @Sendable (CaptureFailure) -> Void) {
        self.type = type
        self.queue = queue
        self.excluded = excluded
        self.onSample = onSample
        self.onFailure = onFailure
    }

    /// - Parameter display: nil 表示哪块屏都行，只要声音时用。
    func start(display: CGDirectDisplayID?, tries: Int = SystemCaptureStream.tries, configuration: @escaping @Sendable () -> SCStreamConfiguration) {
        control.async { [self] in
            self.display = display
            // 每次都重新列：屏幕一有变动，以前的 SCDisplay 就不能用了。
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, error in
                // 只是交给 `control`，这边不再碰它。
                nonisolated(unsafe) let content = content
                control.async { [self] in
                    guard !isClosed else { return }
                    if let error { return fail(error) }
                    guard let content, let found = content.displays.first(where: { display == nil || $0.displayID == display }) else { return fail(SCStreamError(.noCaptureSource)) }
                    if let filter = SCContentFilter(found, of: content, without: excluded()) { return open(found, filter, configuration()) }
                    guard tries > 1 else { return report(.windowsMissing) }
                    control.asyncAfter(deadline: .now() + 0.1) { [self] in start(display: display, tries: tries - 1, configuration: configuration) }
                }
            }
        }
    }

    private func open(_ found: SCDisplay, _ filter: SCContentFilter, _ configuration: SCStreamConfiguration) {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: type, sampleHandlerQueue: queue)
            // 只要声音时画面也得有人收，不然系统每丢一帧就写一条日志。
            if type != .screen { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) }
        } catch { return fail(error) }
        self.filter = filter
        self.stream = stream
        display = found.displayID
        isStarting = true
        stream.startCapture { [self] error in
            control.async { [self] in
                isStarting = false
                // 已经丢掉了才启动成功：再停一次，否则它会一直采下去，菜单栏上的录屏标记也不会灭。
                if isClosed { stopStream() } else if let error { fail(error) }
            }
        }
    }

    func update(_ settings: CaptureSettings, _ completion: @escaping @Sendable (Bool) -> Void) {
        control.async { [self] in
            if !isClosed { stream?.updateConfiguration(.picture(settings)) { completion($0 == nil) } }
        }
    }

    func exclude(_ windows: Set<CGWindowID>, _ completion: @escaping @Sendable (Bool) -> Void) { exclude(windows, tries: Self.tries, completion) }

    private func exclude(_ windows: Set<CGWindowID>, tries: Int, _ completion: @escaping @Sendable (Bool) -> Void) {
        control.async { [self] in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, _ in
                nonisolated(unsafe) let content = content
                control.async { [self] in
                    guard !isClosed, let stream, let content, let found = content.displays.first(where: { $0.displayID == display }) else { return completion(false) }
                    guard let filter = SCContentFilter(found, of: content, without: windows) else {
                        guard tries > 1 else { return completion(false) }
                        return control.asyncAfter(deadline: .now() + 0.1) { [self] in exclude(windows, tries: tries - 1, completion) }
                    }
                    // 单独截图也用它。只换流的话，截到的是一片黑，会以为画面停住了，反复重建。
                    self.filter = filter
                    stream.updateContentFilter(filter) { completion($0 == nil) }
                }
            }
        }
    }

    func takePicture(_ settings: CaptureSettings, _ completion: @escaping @Sendable (VideoFrame?) -> Void) {
        control.async { [self] in
            guard !isClosed, let filter else { return }
            SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: .picture(settings)) { sample, _ in
                completion(sample?.imageBuffer.map { VideoFrame(pixels: $0, capturedAt: LinkClock.now()) })
            }
        }
    }

    func close() {
        control.async { [self] in
            isClosed = true
            stopStream()
        }
    }

    private func stopStream() {
        stream?.stopCapture { [self] _ in
            control.async { [self] in
                // 还在启动的话先留着，等启动有了结果还要再停一次。
                if !isStarting { stream = nil }
            }
        }
    }

    private func fail(_ error: any Error) {
        guard !isClosed else { return }
        // 外面只看该不该重试，到底出了什么错只有这里知道。
        Self.log.error("采集断开 \((error as NSError).code)：\(error.localizedDescription, privacy: .public)")
        // 屏被拔掉时系统也说是人停的，而本进程可能晚一点才知道屏没了，等一会儿再看。
        let isUnclear = (error as? SCStreamError)?.code == .userStopped
        control.asyncAfter(deadline: .now() + (isUnclear ? 1.5 : 0)) { [self] in report(CaptureFailure(error, isDisplayGone: isDisplayGone)) }
    }

    /// 没指定哪一块就看主屏：全熄了的时候它也不在。
    private var isDisplayGone: Bool { Self.isGone(display ?? CGMainDisplayID()) }

    /// 熄了答 0，拔掉了答 −1。
    static func isGone(_ display: CGDirectDisplayID) -> Bool { CGDisplayIsActive(display) <= 0 }

    private func report(_ failure: CaptureFailure) {
        if !isClosed { queue.async { [self] in onFailure(failure) } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == self.type { onSample(sample) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        control.async { [self] in fail(error) }
    }
}

extension ScreenCapture.System {
    static let live = Self(
        now: LinkClock.now,
        open: { display, settings, excluded, queue, onEvent in
            let stream = SystemCaptureStream(type: .screen, queue: queue, excluded: excluded) { sample in
                // 系统给的显示时刻比现在还晚几毫秒，而且忽早忽晚，用收到的时刻。
                if let frame = VideoFrame(captured: sample, at: LinkClock.now()) { onEvent(.frame(frame)) }
            } onFailure: { onEvent(.failed($0)) }
            stream.start(display: display) { .picture(settings) }
            return stream
        },
        observeChanges: ScreenChanges.observe,
        isPermitted: { CGPreflightScreenCaptureAccess() },
        askForContent: { SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in } }
    )
}

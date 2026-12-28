import AppKit
import ScreenCaptureKit
import CoreMedia

final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let window: FrameWindow
    private let queue = DispatchQueue(label: "skydesk.capture", qos: .userInteractive)
    private var stream: SCStream?
    private let encoder: HEVCEncoder
    private let lock = NSLock()
    // Serialize the final epoch check and router handoff with pause/stop without
    // blocking new captures on packet serialization.
    private let delivery = NSLock()
    private let retry: QuietFrameRetry
    private var epoch: UInt64 = 0
    private var active = true
    private var paused = false
    private var configuration = SCStreamConfiguration()
    private var keyframeNeeded = false
    private var received = 0
    private var captured = 0
    private var skipped = 0
    private var encodeMilliseconds: Double = 0
    private var encodedBytes = 0
    private let markIdleGaps: Bool
    private var lastCapture: UInt64?   // capture queue only
    private var idlePending = true     // capture queue only
    private var latestTimestamp = CMTime.invalid
    private var latestImage: CVPixelBuffer?  // capture queue only
    var onFrame: ((VideoFrame) -> Void)?
    var onFailure: ((String) -> Void)?
    let info: StreamInfo

    init(display: SCDisplay, longestEdge: Int, fps: Int, bitrate: Int, inputEnabled: Bool,
         lowLatencyRateControl: Bool, nativeDesktop: Bool = false, clientFeatures: Int = 0, hostName: String? = nil,
         clipboard: Bool = false, files: Bool = false, audio: Bool = false, chroma444: Bool = false, preferSpeed: Bool = false,
         microphone: Bool = false) throws {
        window = .streaming(fps: fps)
        retry = QuietFrameRetry(window: window, fps: fps)
        markIdleGaps = clientFeatures & StreamFeature.idleGapFlags != 0
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let native = CGSize(width: mode?.pixelWidth ?? display.width, height: mode?.pixelHeight ?? display.height)
        let size = DesktopGeometry.pixelSize(native: native, longestEdge: longestEdge)
        info = StreamInfo(width: Int(size.width), height: Int(size.height), fps: fps, bitrate: bitrate,
                          displayName: nativeDesktop ? "iPad Retina desktop" : "Display \(display.displayID)",
                          inputEnabled: inputEnabled, textInputEnabled: inputEnabled,
                          displayBlankingSupported: nativeDesktop && inputEnabled,
                          features: Self.features(client: clientFeatures, inputEnabled: inputEnabled, clipboard: clipboard, files: files, audio: audio, chroma444: chroma444, microphone: microphone), hostName: hostName)
        try info.validate()
        let full = (info.features ?? 0) & StreamFeature.chroma444 != 0
        encoder = try HEVCEncoder(width: info.width, height: info.height, fps: fps, bitrate: bitrate,
                                  lowLatencyRateControl: lowLatencyRateControl, chroma444: full, preferSpeed: preferSpeed)
        super.init()
        let configuration = SCStreamConfiguration()
        configuration.width = info.width; configuration.height = info.height
        configuration.captureResolution = .best
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        // Surfaces stay retained until their encode finishes (measured p99 ≈ 16 ms, first frame ≈ 35 ms).
        // Three surfaces only cover 16.7 ms at 120 Hz, so ScreenCaptureKit ran dry and skipped frames.
        configuration.queueDepth = 8
        // 4:4:4 starts from the screen's own BGRA pixels; the encoder converts them without halving the colour.
        configuration.pixelFormat = full ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        // With a local pointer on the iPad, a second, delayed one in the video would only trail behind it.
        configuration.showsCursor = (info.features ?? 0) & StreamFeature.localCursor == 0
        configuration.capturesAudio = false
        configuration.scalesToFit = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        self.configuration = configuration
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
    }
    private static func features(client: Int, inputEnabled: Bool, clipboard: Bool, files: Bool, audio: Bool, chroma444: Bool, microphone: Bool) -> Int? {
        var value = client & StreamFeature.idleGapFlags != 0 ? StreamFeature.idleGapFlags | StreamFeature.clientStatsLog : 0
        // Without remote input the iPad never moves the pointer, so the video must keep showing it.
        if inputEnabled, client & StreamFeature.localCursor != 0 { value |= StreamFeature.localCursor }
        if client & StreamFeature.pauseVideo != 0 { value |= StreamFeature.pauseVideo }
        if inputEnabled, client & StreamFeature.liveCursorToggle != 0 { value |= StreamFeature.liveCursorToggle }
        if inputEnabled, client & StreamFeature.scrollMomentum != 0 { value |= StreamFeature.scrollMomentum }
        if inputEnabled, client & StreamFeature.gestures != 0 { value |= StreamFeature.gestures }
        if inputEnabled, client & StreamFeature.relativeMouse != 0 { value |= StreamFeature.relativeMouse }
        if inputEnabled, client & (StreamFeature.relativeMouse | StreamFeature.pointerHeldSignal) == StreamFeature.relativeMouse | StreamFeature.pointerHeldSignal {
            value |= StreamFeature.pointerHeldSignal
        }
        if client & StreamFeature.remoteUpdate != 0 { value |= StreamFeature.remoteUpdate }
        if clipboard, client & StreamFeature.clipboardSync != 0 { value |= StreamFeature.clipboardSync }
        if files, client & StreamFeature.fileTransfer != 0 { value |= StreamFeature.fileTransfer }
        if audio, client & StreamFeature.audio != 0 { value |= StreamFeature.audio }
        if microphone, client & StreamFeature.microphone != 0 { value |= StreamFeature.microphone }
        if chroma444, client & StreamFeature.chroma444 != 0 { value |= StreamFeature.chroma444 }
        if client & StreamFeature.deviceKeys != 0 { value |= StreamFeature.deviceKeys }
        if client & StreamFeature.datagramVideo != 0 { value |= StreamFeature.datagramVideo }
        if client & StreamFeature.updateSignals != 0 { value |= StreamFeature.updateSignals }
        return value == 0 ? nil : value
    }
    func start() async throws { try await stream?.startCapture() }
    func stop() async {
        invalidate()
        try? await stream?.stopCapture()
        stream = nil
    }
    private func invalidate() {
        delivery.lock(); defer { delivery.unlock() }
        lock.withLock {
            active = false
            epoch &+= 1
            retry.reset()
        }
    }
    /// While paused nothing is encoded or sent; the first frame after resuming is a keyframe for a fresh decoder.
    func setPaused(_ value: Bool) {
        delivery.lock(); defer { delivery.unlock() }
        lock.withLock {
            guard active, paused != value else { return }
            paused = value
            epoch &+= 1
            retry.reset()
            if !value {
                keyframeNeeded = true
                queue.async { [weak self, epoch] in self?.resendLatest(epoch: epoch) }
            }
        }
    }
    /// Live switch between the Mac drawing its pointer into the video and the iPad drawing it locally.
    @MainActor func setShowsCursor(_ show: Bool) async throws {
        guard configuration.showsCursor != show, let stream else { return }
        configuration.showsCursor = show
        try await stream.updateConfiguration(configuration)
    }
    var isPaused: Bool { lock.withLock { paused } }
    /// Applied on the capture queue, in order with the frames being encoded.
    func setBitrate(_ bitrate: Int) { queue.async { [weak self] in self?.encoder.setBitrate(bitrate) } }
    func statistics() -> (captured: Int, frames: Int, skipped: Int, encodeMS: Double, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        let value = (captured, received, skipped, encodeMilliseconds, encodedBytes)
        captured = 0; received = 0; skipped = 0; encodedBytes = 0
        return value
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { invalidate(); onFailure?(error.localizedDescription) }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: rawStatus) == .complete,
              let image = sampleBuffer.imageBuffer else { return }
        // Kept so a resume can resend the current screen even if it never changes again.
        latestImage = image
        latestTimestamp = sampleBuffer.presentationTimeStamp
        lock.lock(); let enabled = active && !paused; captured += 1; let session = epoch; lock.unlock()
        guard enabled else { return }
        let now = monotonicNanos()
        // Measured against every changed frame, including ones the window drops, so only a real pause counts.
        if let lastCapture, now >= lastCapture, now - lastCapture >= StreamStatistics.idleGapNanos { idlePending = true }
        lastCapture = now
        submit(image, now: now, timestamp: sampleBuffer.presentationTimeStamp, session: session)
    }
    private func schedule(_ wake: QuietFrameRetry.Wake) {
        let deadline: DispatchTime
        switch wake {
        case .timer(let nanos): deadline = DispatchTime(uptimeNanoseconds: nanos)
        case .ack: deadline = .now()
        }
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, let image = self.latestImage else { return }
            self.submit(image, now: monotonicNanos(), timestamp: self.latestTimestamp, wake: wake)
        }
    }

    /// Capture queue only. Serialize reservation and keyframe consumption with lifecycle changes.
    private func submit(_ image: CVPixelBuffer, now: UInt64, timestamp: CMTime,
                        session: UInt64? = nil, wake: QuietFrameRetry.Wake? = nil, resume: Bool = false) {
        lock.lock()
        let reservation: UInt64?
        if let wake {
            // Even an invalidated timer must disarm itself. Reset cleared its pending frame.
            reservation = retry.retry(wake, now: now) { [weak self] in self?.schedule($0) }
        } else {
            guard active, !paused, session == epoch, !resume || keyframeNeeded else { lock.unlock(); return }
            reservation = retry.capture(now: now, schedule: schedule)
            if reservation == nil { skipped += 1 }
        }
        guard let sequence = reservation else { lock.unlock(); return }
        let submittedEpoch = epoch
        let forceKeyframe = keyframeNeeded
        keyframeNeeded = false
        lock.unlock()
        let afterIdle = markIdleGaps && idlePending
        idlePending = false
        encoder.encode(image, sequence: sequence, captureTime: now,
                       timestamp: timestamp, afterIdle: afterIdle, forceKeyframe: forceKeyframe) { [weak self] result in
            guard let self else { return }
            self.delivery.lock()
            defer { self.delivery.unlock() }
            guard self.lock.withLock({ self.active && !self.paused && submittedEpoch == self.epoch }) else { return }
            switch result {
            case .success(let frame):
                self.lock.lock()
                self.received += 1
                self.encodedBytes += frame.bytes.count
                self.encodeMilliseconds = Double(frame.encodeTime - now) / 1_000_000
                self.lock.unlock()
                self.window.markSent(frame.sequence, bytes: frame.bytes.count)
                self.onFrame?(frame)
            case .failure(let error):
                self.window.acknowledge(sequence)
                self.onFailure?(error.localizedDescription)
            }
        }
    }
    /// Capture queue only: re-encodes the newest screen image as a keyframe.
    private func resendLatest(epoch: UInt64) {
        guard let image = latestImage, lock.withLock({ active && !paused }) else { return }
        submit(image, now: monotonicNanos(), timestamp: CMClockGetTime(CMClockGetHostTimeClock()), session: epoch, resume: true)
    }
}

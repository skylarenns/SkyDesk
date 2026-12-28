import AppKit
import QuartzCore

/// Calls back once per refresh of the display the iPad shows, in step with it (build 63). Scrolling used a
/// 120 Hz Timer, which drifts against the display and waits behind anything else on the main thread. The display
/// link starts on demand and stops as soon as the callback says there is nothing left to do.
@MainActor
final class DisplayTicker: NSObject {
    private let onTick: (Double) -> Bool
    private var link: CADisplayLink?
    private var timer: Timer?
    private var watchdog: Timer?
    private var lastRefresh = 0.0
    private var retryAfter: [UInt32: Double] = [:]
    private var nextDiagnostic = 0.0
    /// The screen to follow; the main screen if this gives none.
    var screen: () -> NSScreen? = { nil }
    init(_ onTick: @escaping (Double) -> Bool) { self.onTick = onTick }
    var running: Bool { link != nil || timer != nil }
    func start() {
        guard !running else { return }
        guard let screen = screen() ?? NSScreen.main else { startTimer(); return }
        let display = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let now = CACurrentMediaTime()
        if !retryAfter.isEmpty {
            retryAfter = retryAfter.filter { $0.value > now }
            if let display, retryAfter[display] != nil { startTimer(); return }
        }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        let fastest = Float(max(60, screen.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: fastest, maximum: fastest, preferred: fastest)
        self.link = link
        lastRefresh = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)

        // Check only during active work. Repeated starts must not postpone recovery.
        let watchdog = Timer(fire: Date(timeIntervalSinceNow: 0.05), interval: 0.05, repeats: true) { [weak self] source in
            MainActor.assumeIsolated {
                guard let self, self.watchdog === source,
                      CACurrentMediaTime() - self.lastRefresh >= 0.1 else { return }
                // Avoid paying the stall timeout for every gesture on a silent display.
                let failedAt = CACurrentMediaTime()
                if let display { self.retryAfter[display] = failedAt + 2 }
                if failedAt >= self.nextDiagnostic {
                    self.nextDiagnostic = failedAt + 30
                    MetricsLog.shared.append("host  scroll display link stalled; using a 120 Hz timer")
                }
                self.stop()
                self.startTimer()
            }
        }
        self.watchdog = watchdog
        RunLoop.main.add(watchdog, forMode: .common)
    }
    private func startTimer() {
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] source in
            MainActor.assumeIsolated {
                guard let self, self.timer === source else { return }
                if !self.onTick(CACurrentMediaTime()), self.timer === source { self.stop() }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func stop() {
        watchdog?.invalidate(); watchdog = nil
        link?.invalidate(); link = nil
        timer?.invalidate(); timer = nil
    }
    @objc private func tick(_ link: CADisplayLink) {
        guard self.link === link else { return }
        lastRefresh = CACurrentMediaTime()
        if !onTick(link.targetTimestamp), self.link === link { stop() }
    }
}

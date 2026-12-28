// Serialized by DisplayCapture’s lock. The caller retains the latest image for resume.
// Only schedule crosses threads (ACKs can arrive on the network queue).
final class QuietFrameRetry {
    private let window: FrameWindow
    private let quiet: UInt64
    private var deadline: UInt64?
    private var timerArmed = false
    private var generation: UInt64 = 0

    enum Wake {
        case timer(UInt64)
        case ack(UInt64)
    }

    init(window: FrameWindow, fps: Int) {
        self.window = window
        // Allow jitter and 30/60 Hz content on a 120 Hz stream.
        quiet = max(50_000_000, 2_000_000_000 / UInt64(max(1, fps)))
    }

    func reset() {
        generation &+= 1
        deadline = nil
        window.reset()
    }

    func capture(now: UInt64, schedule: (Wake) -> Void) -> UInt64? {
        generation &+= 1
        deadline = nil
        if let sequence = window.reserve(now: now) { return sequence }
        deadline = now + quiet
        arm(schedule)
        return nil
    }

    private func arm(_ schedule: (Wake) -> Void) {
        guard let deadline, !timerArmed else { return }
        timerArmed = true
        schedule(.timer(deadline))
    }

    func retry(_ wake: Wake, now: UInt64, schedule: @escaping (Wake) -> Void) -> UInt64? {
        switch wake {
        case .timer: timerArmed = false
        case .ack(let token): guard token == generation else { return nil }
        }
        guard let deadline else { return nil }
        guard now >= deadline else { arm(schedule); return nil }
        let token = generation
        guard let sequence = window.reserve(now: now, wakeOnAck: { schedule(.ack(token)) }) else {
            return nil
        }
        self.deadline = nil
        return sequence
    }
}

/// Serialized by DisplayCapture's lock.
struct CaptureLifecycle {
    private(set) var active = true
    private(set) var paused = false
    private(set) var epoch: UInt64 = 0

    mutating func stop(_ retry: QuietFrameRetry) {
        active = false
        epoch &+= 1
        retry.reset()
    }

    mutating func setPaused(_ value: Bool, retry: QuietFrameRetry) -> Bool {
        guard active, paused != value else { return false }
        paused = value
        epoch &+= 1
        retry.reset()
        return true
    }

    // Reset preserves the sequence counter. Suppressing an assigned number
    // would block DatagramReceiveBuffer even for a subsequent TCP keyframe.
    var canDeliverReservedFrame: Bool { active }
}

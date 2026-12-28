import XCTest
@testable import SkyDeskCore

final class QuietFrameRetryTests: XCTestCase {
    func testStaticEndingsAndUnchangedMotion() {
        for (fps, delay, spike, expected) in [(120,8,false,0), (120,25,false,0), (120,73,false,13),
                                             (120,92,false,40), (60,150,false,63), (120,64,true,120),
                                             (60,92,true,120)] {
            var stale = 0
            for count in 120..<240 {
                let period = UInt64(1_000_000_000 / fps)
                let control = FrameWindow.streaming(fps: fps)
                let window = FrameWindow.streaming(fps: fps)
                let retry = QuietFrameRetry(window: window, fps: fps)
                var timer: UInt64?
                var ackWake: QuietFrameRetry.Wake?
                var acks = [(UInt64, UInt64)]()
                var latest = -1
                var last = -1
                var retries = 0
                func schedule(_ wake: QuietFrameRetry.Wake) {
                    switch wake {
                    case .timer(let when):
                        XCTAssertNil(timer)
                        timer = when
                    case .ack:
                        XCTAssertNil(ackWake)
                        ackWake = wake
                    }
                }
                func advance(to end: UInt64) {
                    while true {
                        let ack = acks.first?.0 ?? .max
                        let now = min(ack, timer ?? .max)
                        guard now <= end else { return }
                        let wake: QuietFrameRetry.Wake
                        if now == ack {
                            let sequence = acks.removeFirst().1
                            control.acknowledge(sequence, now: now)
                            window.acknowledge(sequence, now: now)
                            guard let pending = ackWake else { continue }
                            ackWake = nil
                            wake = pending
                        } else {
                            timer = nil
                            wake = .timer(now)
                        }
                        if let id = retry.retry(wake, now: now, schedule: schedule) {
                            retries += 1
                            last = latest
                            window.markSent(id, now: now)
                            acks.append((now + UInt64(delay) * 1_000_000, id))
                        }
                    }
                }
                for i in 0..<count {
                    let now = UInt64(i) * period
                    advance(to: now)
                    latest = i
                    let id = retry.capture(now: now, schedule: schedule)
                    XCTAssertEqual(id, control.reserve(now: now))
                    if let id {
                        window.markSent(id, now: now)
                        control.markSent(id, now: now)
                        let ms = spike && i < count - 5 ? 8 : delay
                        acks.append((now + UInt64(ms) * 1_000_000, id))
                        last = i
                    }
                }
                XCTAssertEqual(retries, 0)
                let dropped = last != latest
                if dropped { stale += 1 }
                advance(to: UInt64(count) * period + 1_000_000_000)
                XCTAssertEqual(last, latest)
                XCTAssertEqual(retries, dropped ? 1 : 0)
                XCTAssertNil(timer)
            }
            XCTAssertEqual(stale, expected)
        }
    }

    func testQueuedWakeCannotReplayAfterResetOrFreshCapture() throws {
        for reset in [false, true] {
            let window = FrameWindow.streaming(fps: 120)
            let retry = QuietFrameRetry(window: window, fps: 120)
            var wakes = [QuietFrameRetry.Wake]()
            func schedule(_ wake: QuietFrameRetry.Wake) { wakes.append(wake) }
            let first = try XCTUnwrap(retry.capture(now: 0, schedule: schedule))
            XCTAssertNotNil(retry.capture(now: 1, schedule: schedule))
            XCTAssertNil(retry.capture(now: 2, schedule: schedule))
            XCTAssertNil(retry.retry(wakes.removeFirst(), now: 60_000_000, schedule: schedule))
            XCTAssertTrue(wakes.isEmpty) // No polling while blocked.
            window.acknowledge(first, now: 70_000_000)
            let queued = try XCTUnwrap(wakes.first)
            if reset { retry.reset() }
            else { XCTAssertNotNil(retry.capture(now: 71_000_000, schedule: schedule)) }
            XCTAssertNil(retry.retry(queued, now: 72_000_000, schedule: schedule))
        }
    }

    func testResetWithTimerArmedAndNewSession() throws {
        let window = FrameWindow.streaming(fps: 120)
        let retry = QuietFrameRetry(window: window, fps: 120)
        var wakes = [QuietFrameRetry.Wake]()
        func schedule(_ wake: QuietFrameRetry.Wake) { wakes.append(wake) }
        for now in 0...2 { _ = retry.capture(now: UInt64(now), schedule: schedule) }
        retry.reset()
        XCTAssertNil(retry.retry(wakes.removeFirst(), now: 50_000_002, schedule: schedule))
        XCTAssertNil(window.oldestAge(now: 50_000_002))
        let first = try XCTUnwrap(retry.capture(now: 60_000_000, schedule: schedule))
        XCTAssertNotNil(retry.capture(now: 61_000_000, schedule: schedule))
        XCTAssertNil(retry.capture(now: 62_000_000, schedule: schedule))
        XCTAssertNil(retry.capture(now: 95_000_000, schedule: schedule))
        window.acknowledge(first, now: 100_000_000)
        XCTAssertEqual(wakes.count, 1)
        XCTAssertNil(retry.retry(wakes.removeFirst(), now: 112_000_000, schedule: schedule))
        XCTAssertNotNil(retry.retry(wakes.removeFirst(), now: 145_000_000, schedule: schedule))
        XCTAssertTrue(wakes.isEmpty)
    }

    func testReservedCompletionAcrossPauseKeepsResumeInOrder() throws {
        for completeDuringPause in [true, false] {
            let retry = QuietFrameRetry(window: .streaming(fps: 120), fps: 120)
            var lifecycle = CaptureLifecycle()
            var receiver = DatagramReceiveBuffer(first: 1)
            var delivered = [UInt64]()
            var wakes = [QuietFrameRetry.Wake]()
            func schedule(_ wake: QuietFrameRetry.Wake) { wakes.append(wake) }
            func complete(_ id: UInt64) {
                guard lifecycle.canDeliverReservedFrame else { return }
                delivered += receiver.insert(frame: id, bytes: Data([UInt8(id)])).map(\.frame)
            }
            let first = try XCTUnwrap(retry.capture(now: 0, schedule: schedule))
            complete(first)
            let second = try XCTUnwrap(retry.capture(now: 1, schedule: schedule))
            XCTAssertNil(retry.capture(now: 2, schedule: schedule))
            XCTAssertTrue(lifecycle.setPaused(true, retry: retry))
            if completeDuringPause { complete(second) }
            XCTAssertTrue(lifecycle.setPaused(false, retry: retry))
            let resume = try XCTUnwrap(retry.capture(now: 3, schedule: schedule))
            complete(resume)
            if !completeDuringPause { complete(second) }
            XCTAssertEqual(delivered, [1, 2, 3])
            XCTAssertNil(retry.retry(wakes.removeFirst(), now: 60_000_000, schedule: schedule))
            lifecycle.stop(retry)
            XCTAssertFalse(lifecycle.canDeliverReservedFrame)
        }
    }
}

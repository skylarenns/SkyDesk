import Foundation

/// The video queue owns admission and lifecycle changes. VideoToolbox can complete on another thread.
final class VideoGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var paused = false
    private var needKeyframe = false

    func pause() {
        lock.withLock {
            generation &+= 1
            paused = true
        }
    }

    /// Reset waits for pending callbacks, so never hold the lock while draining the decoder.
    func resume(reset: () -> Void) {
        reset()
        lock.withLock {
            needKeyframe = true
            paused = false
        }
    }

    func admit(keyframe: Bool) -> UInt64? {
        lock.withLock {
            guard !paused, !needKeyframe || keyframe else { return nil }
            needKeyframe = false
            return generation
        }
    }

    /// Serialize publication and close requests with pause. Neither action may reenter this gate.
    func complete<Image>(_ ticket: UInt64, _ result: Result<Image, Error>,
                         publish: (Image) -> Void, close: (Error) -> Void, ack: () -> Void) {
        let acknowledge = lock.withLock {
            guard ticket == generation else { return true }
            switch result {
            case .success(let image): publish(image); return true
            case .failure(let error): close(error); return false
            }
        }
        if acknowledge { ack() }
    }
}

#!/bin/bash
# Exercise the production ticker on the main run loop without touching a display or injecting input.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import QuartzCore

typealias NSDeviceDescriptionKey = String
@MainActor class MetricsLog {
    static let shared = MetricsLog()
    var count = 0
    func append(_ message: String) { count += 1 }
}
@MainActor class NSScreen {
    var deviceDescription: [String: Any] = ["NSScreenNumber": NSNumber(value: 1)]
    static let main: NSScreen? = NSScreen()
    let maximumFramesPerSecond = 120
    func displayLink(target: DisplayTicker, selector: Int) -> FakeLink { FakeLink() }
}
class FakeLink {
    var preferredFrameRateRange = CAFrameRateRange.default
    var targetTimestamp: Double { CACurrentMediaTime() }
    var invalidated = false
    func add(to: RunLoop, forMode: RunLoop.Mode) {}
    func invalidate() { invalidated = true }
}
SWIFT
sed -e '/^import AppKit/d' -e 's/CADisplayLink/FakeLink/g' -e 's/#selector(tick(_:))/0/' \
    -e 's/@objc private func tick/func tick/' -e 's/private var /var /g' \
    Sources/Host/DisplayTicker.swift >> "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
@main struct Test {
    @MainActor static func main() {
        func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var delays = [Double]()
        var started = 0.0
        let burst = DisplayTicker { now in
            delays.append((now - started) * 1000)
            return false
        }
        for _ in 0..<5 {
            started = CACurrentMediaTime()
            burst.start()
            while burst.running && CACurrentMediaTime() - started < 0.5 { pump(0.002) }
            precondition(!burst.running)
        }
        print("Silent screen first tick (ms)", delays)

        precondition(delays[0] >= 95 && delays.dropFirst().allSatisfy { $0 < 80 })
        precondition(MetricsLog.shared.count == 1)
        let other = NSScreen()
        other.deviceDescription["NSScreenNumber"] = 2
        burst.screen = { other }
        burst.start()
        precondition(burst.link != nil)
        burst.tick(burst.link!)
        burst.screen = { nil }
        burst.start()
        precondition(burst.timer != nil)
        burst.stop()
        pump(2.1)
        burst.start()
        precondition(burst.link != nil)
        pump(0.3)
        precondition(!burst.running && MetricsLog.shared.count == 1)

        var ticks = 0
        let ticker = DisplayTicker { _ in ticks += 1; return true }
        ticker.start()
        let silent = ticker.link!
        for _ in 0..<30 { ticker.start(); pump(0.01) }
        precondition(silent.invalidated && ticks > 0 && ticker.timer != nil)
        let before = ticks
        ticker.tick(silent)
        precondition(ticks == before)
        ticker.stop()
        precondition(MetricsLog.shared.count == 2)
        ticker.screen = { other }
        ticker.start()
        let healthy = ticker.link!
        for _ in 0..<20 { ticker.tick(healthy); pump(0.01) }
        precondition(ticks == before + 20 && !healthy.invalidated)
        ticker.stop()
        ticker.start()
        ticker.tick(healthy)
        ticker.stop()
        pump(0.2)
        precondition(ticks == before + 20 && !ticker.running && ticker.watchdog == nil)

        var glide = ScrollMomentum(velocity: CGPoint(x: 0, y: 80))!
        var distance = 0.0
        var last: Double?
        let momentum = DisplayTicker { now in
            defer { last = now }
            guard let last else { return true }
            guard let step = glide.step(now - last) else { return false }
            distance += step.y
            return true
        }
        momentum.start()
        let link = momentum.link!
        momentum.tick(link)
        pump(1.5) // No more input or display callbacks.
        precondition(link.invalidated && !momentum.running && momentum.watchdog == nil)
        precondition((33...36).contains(distance))
        precondition(MetricsLog.shared.count == 3)
        print("PASS silent, healthy, stale, cancelled, late stall. Glide points:", distance)
    }
}
SWIFT
swiftc -parse-as-library -O "$tmp/main.swift" Sources/Core/ScrollMotion.swift -o "$tmp/test"
"$tmp/test"

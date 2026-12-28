#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the production scheduler with the entire AX implementation removed.
sed '/^    private func readFocus()/,$d' Sources/Host/RemoteFocusMonitor.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
    func drain() { queue.sync {} }
    var reader: () -> RemoteTextFocus = { .none }
    private func readFocus() -> RemoteTextFocus { reader() }
}
enum RemoteTextFocus: Equatable { case none, stale }

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func burst(delay: Double, spacing: Double, count: Int) {
    let monitor = RemoteFocusMonitor(bounds: .zero)
    let initial = DispatchSemaphore(value: 0)
    var times = [Double]()
    var reads = 0
    monitor.reader = {
        reads += 1
        Thread.sleep(forTimeInterval: delay / 1000)
        return .none
    }
    monitor.onFocus = { _ in times.append(now()); initial.signal() }
    monitor.start()
    precondition(initial.wait(timeout: .now() + 2) == .success)
    let start = now()
    var last = start
    for i in 0..<count {
        if i > 0 { Thread.sleep(forTimeInterval: spacing / 1000) }
        last = now()
        monitor.checkAfterClick()
    }
    Thread.sleep(forTimeInterval: 0.55)
    monitor.stop()
    monitor.drain()
    let forced = times.dropFirst()
    let first = forced.first! - start
    let tail = forced.last! - last
    print("delay", delay, "events", count, "reads", reads, "forced", forced.count,
          "first ms", Int(first), "tail ms", Int(tail))
    precondition(first >= 58 && first < 160 + delay)
    precondition(tail >= 58 + delay && tail < 160 + 2 * delay)
    precondition(forced.count >= 2 && forced.count <= count)
    if delay > spacing || spacing < 60 { precondition(forced.count < count) }
}
burst(delay: 0, spacing: 80, count: 20)
burst(delay: 0, spacing: 5, count: 60)
burst(delay: 160, spacing: 80, count: 20)

let monitor = RemoteFocusMonitor(bounds: .zero)
let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
var blocked = true
var delivered = [RemoteTextFocus]()
monitor.reader = {
    if blocked {
        blocked = false
        entered.signal()
        release.wait()
        return .stale
    }
    return .none
}
monitor.onFocus = { delivered.append($0) }
monitor.start()
precondition(entered.wait(timeout: .now() + 1) == .success)
monitor.checkAfterClick()
monitor.stop()
monitor.start()
release.signal()
Thread.sleep(forTimeInterval: 0.3)
monitor.stop()
precondition(delivered == [.none])
print("restart passed")
SWIFT
swift "$tmp/main.swift"

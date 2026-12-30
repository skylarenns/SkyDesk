#!/bin/bash
# Compile the host's actual queue and geometry code against synthetic AX calls.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -E '/^enum DisplayLog/,$d; s/AXUIElement(CopyAttributeValue|SetAttributeValue|IsAttributeSettable|SetMessagingTimeout)/fake\1/g' Sources/Host/WindowMigrator.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
enum DisplayLog {
    static func write(_ line: String) {}
    static func displays() -> String { "" }
}
extension WindowMigrator {
    @MainActor func disconnectBeforeStart() async -> Int {
        queue.suspend()
        Task { @MainActor in
            self.restore(mac: desktop) { true }
            self.queue.resume()
        }
        return await migrate(to: desktop, mac: desktop, desktops: [desktop], apps: apps)
    }
    func drain() { queue.sync {} }
    var savedFrames: [CGRect] { queue.sync { entries.map(\.lastSeen) } }
}

let migrator = WindowMigrator()
let desktop = CGRect(x: 0, y: 0, width: 1000, height: 800)
var position = CGPoint(x: 100, y: 100)
var extent = CGSize(width: 400, height: 300)
var calls = 0, freezeAt = 0, writes = 0
var appReads = 0, delay: UInt32 = 0
func tick() {
    calls += 1
    if calls == freezeAt { migrator.freeze() }
}
func fakeSetMessagingTimeout(_ element: AXUIElement, _ seconds: Float) {}
func fakeIsAttributeSettable(_ element: AXUIElement, _ key: CFString, _ result: inout DarwinBoolean) -> AXError {
    tick()
    result = true
    return .success
}
func fakeCopyAttributeValue(_ element: AXUIElement, _ key: CFString, _ value: inout CFTypeRef?) -> AXError {
    tick()
    switch key as String {
    case kAXWindowsAttribute:
        appReads += 1
        if delay > 0 {
            if appReads == 3 { migrator.freeze() }
            if appReads >= 3 { usleep(delay) }
            value = [element] as NSArray
        } else { value = [element, element] as NSArray }
    case kAXRoleAttribute: value = kAXWindowRole as NSString
    case kAXPositionAttribute: value = AXValueCreate(.cgPoint, &position)
    case kAXSizeAttribute: value = AXValueCreate(.cgSize, &extent)
    default: value = NSNumber(value: false)
    }
    return .success
}
func fakeSetAttributeValue(_ element: AXUIElement, _ key: CFString, _ value: AXValue) {
    tick()
    writes += 1
}

let apps: [pid_t] = [111, 222]
Task.detached {
    position.x = 1500
    delay = 250_000
    let start = DispatchTime.now().uptimeNanoseconds
    let moved = await migrator.migrate(to: desktop, mac: desktop, desktops: [desktop],
                                       apps: (101...114).map { pid_t($0) })
    let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    print("slow migration: \(elapsed) ms, \(appReads) reads, \(moved) placements, \(writes) writes")
    fflush(stdout)
    precondition(appReads == 3 && moved == 2 && writes == 6 && migrator.savedFrames.count == 2)
    delay = 0
    for stop in 1...16 {
        freezeAt = stop
        calls = 0
        writes = 0
        _ = await migrator.migrate(to: desktop, mac: desktop, desktops: [desktop], apps: apps)
        precondition(calls == stop)
        precondition(migrator.savedFrames.count == (stop >= 12 ? 1 : 0))
    }
    // A queued migration must not thaw on disconnect or erase the prior record.
    position.x = 100
    freezeAt = 0
    calls = 0
    writes = 0
    appReads = 0
    let stale = await migrator.disconnectBeforeStart()
    migrator.drain()
    precondition(stale == 0 && appReads == 0 && writes == 6 && migrator.savedFrames.isEmpty)
    // Freeze inside each AX operation through the first placement and readback.
    for stop in 1...16 {
        freezeAt = 0
        position.x = 100
        let normal = await migrator.migrate(to: desktop, mac: desktop, desktops: [desktop], apps: apps)
        precondition(normal == 0)
        let before = migrator.savedFrames
        precondition(before.count == 4)
        position.x = 1500
        calls = 0
        writes = 0
        freezeAt = stop
        migrator.sweep(target: desktop, apps: apps, strict: true)
        migrator.sweep(target: desktop, apps: apps, strict: false)
        migrator.drain()
        precondition(calls == stop && migrator.savedFrames == before, "stale work after AX call \(stop)")
    }
    writes = 0
    migrator.restore(mac: desktop) { true }
    migrator.drain()
    precondition(writes == 4 * 2 * 3 && migrator.savedFrames.isEmpty)
    print("16 freeze points passed, all four records restored in both passes")
    exit(0)
}
dispatchMain()
SWIFT
swiftc Sources/Core/WindowPlacement.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"

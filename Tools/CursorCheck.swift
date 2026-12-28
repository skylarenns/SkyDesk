// Run Tools/check-cursor.sh [baseline-revision].
import AppKit

@MainActor private var widths = [Int]()
@MainActor private var reject = 0
@MainActor func encodeFixture(_ bitmap: NSBitmapImageRep) -> Data? {
    widths.append(bitmap.pixelsWide)
    if reject > 0 {
        reject -= 1
        return reject == 0 ? Data(count: 38_001) : nil
    }
    return bitmap.representation(using: .png, properties: [:])
}

@main @MainActor struct CursorCheck {
    static let desktop = CGSize(width: 1920, height: 1080)

    static func fixture(_ side: Int, _ color: NSColor) -> NSCursor {
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3)).fill()
            return true
        }
        return NSCursor(image: image, hotSpot: .zero)
    }

    static func main() {
        _ = NSApplication.shared
        let mode = CommandLine.arguments[1]
        let monitor = CursorMonitor(desktop: desktop)
        var sent = [Data]()
        monitor.onCursor = { sent.append($0.png) }
        let cursor = fixture(32, .black)
        reject = 2
        monitor.poll(cursor)
        monitor.poll(cursor)
        monitor.poll(cursor)
        precondition(widths == (mode == "current" ? [128, 96, 64, 128] : [128, 96, 64, 128, 128]))
        precondition(sent.count == 2)
        let image = cursor.image
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 5, y: 5, width: 4, height: 4).fill()
        image.unlockFocus()
        monitor.poll(cursor)
        precondition(sent.count == 3 && sent[2] != sent[1])

        func measure(_ name: String, _ a: NSCursor, _ b: NSCursor) {
            let m = CursorMonitor(desktop: desktop)
            m.poll(b)
            widths.removeAll()
            var samples = [UInt64]()
            for i in 0..<200 {
                let start = DispatchTime.now().uptimeNanoseconds
                autoreleasepool { m.poll(i.isMultiple(of: 2) ? a : b) }
                samples.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            samples.sort()
            precondition(widths.count == (mode == "current" && a === b ? 0 : samples.count))
            print(mode, name, "median/p95 ns", samples[100], samples[189], "encodes", widths.count)
        }
        measure("arrow", .arrow, .arrow)
        measure("arrow/IBeam", .arrow, .iBeam)
        for side in [32, 64, 128] {
            let a = fixture(side, .black)
            measure("fixed-\(side)", a, a)
            measure("changed-\(side)", a, fixture(side, .red))
        }
    }
}

import XCTest
@testable import SkyDeskCore

final class TextChunksTests: XCTestCase {
    private func check(_ text: String) {
        var expected: [[UInt16]] = []
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if expected.isEmpty || expected[expected.count - 1].count + units.count > 20 {
                expected.append([])
            }
            expected[expected.count - 1] += units
        }
        var actual: [[UInt16]] = []
        forEachTextChunk(text) { actual.append($0) }
        XCTAssertEqual(actual, expected)
    }

    func testBoundariesAndMixedText() {
        for count in [0, 1, 18, 19, 20, 21, 39, 40, 8192] {
            let prefix = String(repeating: "x", count: count)
            check(prefix)
            check(prefix + "🎙️漢字e\u{301}\r\n👩‍💻\0\u{10000}\u{10FFFF}")
        }
    }

    func testRandomScalarsMatchOriginalChunks() {
        var seed: UInt32 = 42
        func next() -> UInt32 {
            seed = seed &* 1664525 &+ 1013904223
            return seed
        }
        for _ in 0..<1000 {
            var text = ""
            for _ in 0..<(next() % 128) {
                let limit: UInt32 = next() < 0x80000000 ? 0x10000 : 0x110000
                if let scalar = Unicode.Scalar(next() % limit) {
                    text.unicodeScalars.append(scalar)
                }
            }
            check(text)
        }
    }
}

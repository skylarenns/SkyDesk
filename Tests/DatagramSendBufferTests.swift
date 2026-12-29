import XCTest
@testable import SkyDeskCore

final class DatagramSendBufferTests: XCTestCase {
    func testContinuousBacklogBoundsConsumedStorageAndPreservesOrder() throws {
        var sender = DatagramSendBuffer()
        sender.parityGroup = 2
        let bytes = Data(repeating: 7, count: DatagramPacket.payloadSize + 1)
        for frame in UInt64(0)..<2000 {
            let now = Double(frame) / 60
            XCTAssertTrue(sender.add(frame: frame, bytes: bytes, now: now))
            guard frame > 0 else { continue }
            let previous = frame - 1
            XCTAssertNil(sender.next(budget: 0, now: now))
            for index in 0..<2 {
                let packet = try XCTUnwrap(sender.next(budget: 1180, now: now))
                guard case .data(previous, index, _, _) = packet else { return XCTFail("Out of order") }
            }
            if previous.isMultiple(of: 2) {
                let packet = try XCTUnwrap(sender.next(budget: 1180, now: now))
                guard case .parity(previous, 0, _, _, _, _) = packet else { return XCTFail("Missing parity") }
            }
            // Odd frames leave stale parity for the next dequeue to skip.
            sender.acknowledge(previous, now: now)
        }
        XCTAssertTrue(sender.pending)
        XCTAssertLessThan(sender.queuedStorageCount, 2048)
    }

    func testSlicedInputSurvivesMutationRepairAndFallback() throws {
        let size = DatagramPacket.payloadSize
        for tail in [1, 37, size] {
            var sender = DatagramSendBuffer()
            sender.parityGroup = 2
            var input = Data((0..<(17 + size + tail)).map { UInt8(truncatingIfNeeded: $0) }).dropFirst(17)
            XCTAssertEqual(input.startIndex, 17)
            let original = Data(input)
            XCTAssertTrue(sender.add(frame: 2, bytes: input, now: 0))
            input[input.startIndex] ^= 255
            XCTAssertTrue(sender.add(frame: 1, bytes: input, now: 0))

            let first = original.prefix(size), last = original.suffix(tail)
            var parity = Data(first)
            for (index, byte) in last.enumerated() { parity[index] ^= byte }
            let expected: [DatagramPacket] = [
                .data(frame: 2, index: 0, count: 2, payload: first),
                .data(frame: 2, index: 1, count: 2, payload: last),
                .parity(frame: 2, group: 0, count: 2, groupSize: 2, lastLength: tail, payload: parity)
            ]
            for packet in expected {
                XCTAssertEqual(sender.next(budget: size, now: 0)?.encoded(), packet.encoded())
            }
            sender.request([.init(frame: 2, range: 1...1)], now: 1)
            XCTAssertEqual(sender.next(budget: size, now: 1), expected[1])
            let fallback = sender.unacknowledged()
            sender.removeAll()
            XCTAssertEqual(sender.bytesHeld, 0)
            XCTAssertEqual(fallback.map(\.frame), [1, 2])
            XCTAssertEqual(fallback.map(\.bytes), [input, original])
        }
    }

    func testAckAndResetReleaseFrameStorageWithQueuedPieces() {
        for reset in [false, true] {
            var sender = DatagramSendBuffer()
            let released = expectation(description: "Frame storage released")
            do {
                let storage = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
                storage.initializeMemory(as: UInt8.self, repeating: 1, count: 4096)
                let bytes = Data(bytesNoCopy: storage, count: 4096, deallocator: .custom { pointer, _ in
                    pointer.deallocate()
                    released.fulfill()
                })
                XCTAssertTrue(sender.add(frame: 1, bytes: bytes, now: 0))
            }
            XCTAssertEqual(sender.bytesHeld, 4096)
            if reset { sender.removeAll() } else { sender.acknowledge(1) }
            XCTAssertEqual(sender.bytesHeld, 0)
            XCTAssertTrue(sender.unacknowledged().isEmpty)
            withExtendedLifetime(sender) { wait(for: [released], timeout: 1) }
        }
    }
}

import XCTest
@testable import SkyDeskCore

final class DatagramNackTests: XCTestCase {
    func testLegacyWireAndOutboundBoundaries() {
        let entries = (0..<120).map { DatagramPacket.Missing(frame: UInt64($0), range: $0.isMultiple(of: 2) ? nil : $0...$0) }
        let legacy = DatagramPacket.nack(entries).encoded()
        XCTAssertEqual(legacy.count, 1442)
        XCTAssertEqual(DatagramPacket(legacy), .nack(entries))
        for count in [0, 1, 98, 99, 120] {
            let request = Array(entries.prefix(count))
            var packets = [Data]()
            DatagramPacket.sendNacks(request) { packets.append($0) }
            XCTAssertEqual(packets.count, (count + 97) / 98)
            var decoded = [DatagramPacket.Missing]()
            for packet in packets {
                XCTAssertLessThanOrEqual(packet.count, 1180)
                guard case let .nack(items)? = DatagramPacket(packet) else { return XCTFail() }
                decoded += items
            }
            XCTAssertEqual(decoded, request)
        }
    }

    func testRepeatedLossAcrossTwoMaximumFrames() {
        var receiver = DatagramReceiveBuffer(first: 0)
        var sender = DatagramSendBuffer()
        let frames = [UInt8(1), 2].map { Data(repeating: $0, count: 256_000) }
        for (index, bytes) in frames.enumerated() {
            XCTAssertTrue(sender.add(frame: UInt64(index), bytes: bytes, now: 0))
        }
        while case let .data(frame, index, count, bytes)? = sender.next(budget: 2000, now: 0) {
            if index % 4 != 2 {
                _ = receiver.insert(frame: frame, index: index, count: count, payload: bytes, now: 0.005)
            }
        }
        XCTAssertTrue(receiver.missing(now: 0.006).isEmpty)
        var delivered = [Data]()
        for tick in 0..<10 {
            let now = 0.008 + Double(tick) * 0.020
            let missing = receiver.missing(now: now)
            XCTAssertEqual(DatagramPacket.nack(missing).encoded().count, 1298)
            var packets = [Data]()
            DatagramPacket.sendNacks(missing) { packets.append($0) }
            XCTAssertEqual(packets.map(\.count), [1178, 122])
            // Lose nine rounds of feedback, then deliver both requests in reverse.
            guard tick == 9 else { continue }
            for wire in packets.reversed() where wire.count <= 1200 {
                guard case let .nack(items)? = DatagramPacket(wire) else { return XCTFail() }
                sender.request(items, now: now + 0.005)
            }
            while case let .data(frame, index, count, bytes)? = sender.next(budget: 2000, now: now + 0.005) {
                delivered += receiver.insert(frame: frame, index: index, count: count, payload: bytes, now: now + 0.010).map(\.bytes)
            }
        }
        XCTAssertEqual(delivered, frames)
    }
}

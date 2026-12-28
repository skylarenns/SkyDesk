import XCTest
@testable import SkyDeskCore

/// A deterministic random source, so a failing run can be repeated exactly.
private struct Lottery: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state >> 11 | state << 53 }
    mutating func chance(_ probability: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < probability }
}

final class DatagramVideoTests: XCTestCase {
    func testRejectedPacketsPreserveProgressAndCopiedBuffersFinishIndependently() {
        var first = DatagramReceiveBuffer(first: 1)
        let piece = Data(repeating: 1, count: DatagramPacket.payloadSize)
        _ = first.insert(frame: 1, index: 0, count: 2, payload: piece, now: 0)
        var second = first
        XCTAssertTrue(first.insert(frame: 1, index: -1, count: 2, payload: piece, now: 0).isEmpty)
        XCTAssertTrue(first.insertParity(frame: 1, group: Int.max, count: 2, groupSize: 2, lastLength: 1,
                                         payload: piece, now: 0).isEmpty)
        _ = first.insert(frame: 1, index: 1, count: 3, payload: piece, now: 0)
        _ = first.insert(frame: 1, index: 0, count: 2, payload: Data([9]), now: 0)
        XCTAssertEqual(first.duplicates, 1)
        _ = first.insertParity(frame: 1, group: 0, count: 3, groupSize: 2, lastLength: 1, payload: piece, now: 0)
        let rebuilt = first.insertParity(frame: 1, group: 0, count: 2, groupSize: 2, lastLength: 1,
                                         payload: Data([3]), now: 0.2)
        XCTAssertEqual(rebuilt.first?.bytes, piece + Data([2]))
        XCTAssertEqual(first.piecesRebuilt, 1)
        XCTAssertEqual(second.piecesRebuilt, 0)
        XCTAssertEqual(second.insert(frame: 1, index: 1, count: 2, payload: Data([4]), now: 0.2).first?.bytes,
                       piece + Data([4]))
    }

    func testFullBufferRejectsNewFramesButAcceptsDataAndParityForExistingFrames() {
        var buffer = DatagramReceiveBuffer(first: 1)
        let limit = DatagramReceiveBuffer.maximumWaiting
        for frame in 1...UInt64(limit) {
            _ = buffer.insert(frame: frame, index: 0, count: 2, payload: Data([1]), now: 0)
        }
        let extra = UInt64(limit + 1)
        _ = buffer.insert(frame: extra, index: 0, count: 2, payload: Data([9]), now: 0)
        _ = buffer.insertParity(frame: extra, group: 1, count: 2, groupSize: 1, lastLength: 1, payload: Data([9]), now: 0)
        XCTAssertEqual(buffer.waiting, limit)
        XCTAssertEqual(buffer.piecesReceived, limit)
        XCTAssertEqual(buffer.piecesRebuilt, 0)
        let recovered = buffer.insertParity(frame: 2, group: 1, count: 2, groupSize: 1,
                                            lastLength: 1, payload: Data([3]), now: 1)
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(buffer.waiting, limit)
        let ready = buffer.insert(frame: 1, index: 1, count: 2, payload: Data([2]), now: 1)
        XCTAssertEqual(ready.map(\.bytes), [Data([1, 2]), Data([1, 3])])
        XCTAssertEqual(buffer.waiting, limit - 2)
    }

    func testReconnectDiscardsPartialFrameBeforeSequenceReuse() {
        var buffer = DatagramReceiveBuffer(first: 1)
        _ = buffer.insert(frame: 2, index: 0, count: 2, payload: Data([9]), now: 0)
        buffer = DatagramReceiveBuffer()
        XCTAssertTrue(buffer.insert(frame: 2, index: 1, count: 2, payload: Data([2]), now: 1).isEmpty)
        XCTAssertEqual(buffer.insert(frame: 1, bytes: Data([0])).map(\.frame), [1])
        XCTAssertEqual(buffer.insert(frame: 2, index: 0, count: 2, payload: Data([1]), now: 1.2).first?.bytes,
                       Data([1, 2]))
    }

    func testPacketsSurviveTheWireAndRubbishIsRejected() {
        let session = UUID()
        let packets: [DatagramPacket] = [
            .data(frame: 77, index: 3, count: 9, payload: Data([1, 2, 3])),
            .nack([.init(frame: 5, range: 2...4), .init(frame: 6, range: nil)]),
            .hello(session), .ready(session)
        ]
        for packet in packets { XCTAssertEqual(DatagramPacket(packet.encoded()), packet) }
        XCTAssertNil(DatagramPacket(Data()))
        XCTAssertNil(DatagramPacket(Data([9, 1, 2])))
        XCTAssertNil(DatagramPacket(Data([3, 1, 2])))                                         // hello without a full session
        XCTAssertNil(DatagramPacket(DatagramPacket.data(frame: 1, index: 0, count: 1, payload: Data()).encoded()))
        var bad = DatagramPacket.data(frame: 1, index: 0, count: 1, payload: Data([1])).encoded()
        bad[9] = 0; bad[10] = 5                                                              // index 5 of 1
        XCTAssertNil(DatagramPacket(bad))
        XCTAssertLessThanOrEqual(DatagramPacket.data(frame: 1, index: 0, count: 1, payload: Data(count: DatagramPacket.payloadSize)).encoded().count, 1_200)
    }

    func testPacketHeadersAtUnalignedSliceOffsets() throws {
        var random = Lottery(state: 137)
        for offset in 1...16 {
            let frame = random.next()
            let payload = Data((0..<DatagramPacket.payloadSize).map { _ in UInt8(truncatingIfNeeded: random.next()) })
            let packets: [(DatagramPacket, Int)] = [
                (.data(frame: frame, index: 256, count: 257, payload: payload), 14),
                (.parity(frame: frame, group: 32, count: 257, groupSize: 8, lastLength: 513, payload: payload), 17),
                (.nack([.init(frame: frame, range: nil), .init(frame: ~frame, range: 256...513)]), 26),
                (.hello(UUID()), 17), (.ready(UUID()), 17)
            ]
            for (packet, minimum) in packets {
                let wire = packet.encoded()
                let slice = (Data(count: offset) + wire + Data(count: 32)).dropFirst(offset).prefix(wire.count)
                let decoded = try XCTUnwrap(DatagramPacket(slice))
                XCTAssertEqual(decoded, packet)
                XCTAssertEqual(decoded.encoded(), wire)
                for length in 0..<minimum { XCTAssertNil(DatagramPacket(slice.prefix(length))) }
                XCTAssertNil(DatagramPacket(wire + Data([0])))
                switch decoded {
                case .data(_, _, _, let bytes), .parity(_, _, _, _, _, let bytes):
                    XCTAssertEqual(bytes.startIndex, 0)
                default: break
                }
            }
        }
    }

    func testAFrameArrivingInAnyOrderIsReleasedWholeAndInSequence() {
        var send = DatagramSendBuffer()
        let first = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0) }), second = Data(repeating: 7, count: 500)
        XCTAssertTrue(send.add(frame: 1, bytes: first, now: 0)); XCTAssertTrue(send.add(frame: 2, bytes: second, now: 0))
        var packets: [DatagramPacket] = []
        while let packet = send.next(budget: 10_000, now: 0) { packets.append(packet) }
        XCTAssertEqual(packets.count, 4)                                                      // 3 pieces + 1
        var receive = DatagramReceiveBuffer(first: 1)
        var released: [(frame: UInt64, bytes: Data)] = []
        for packet in packets.reversed() {
            guard case .data(let frame, let index, let count, let payload) = packet else { return XCTFail() }
            released += receive.insert(frame: frame, index: index, count: count, payload: payload, now: 0.001)
        }
        XCTAssertEqual(released.map(\.frame), [1, 2]); XCTAssertEqual(released[0].bytes, first); XCTAssertEqual(released[1].bytes, second)
        // Late copies change nothing.
        guard case .data(let frame, let index, let count, let payload) = packets[0] else { return XCTFail() }
        XCTAssertTrue(receive.insert(frame: frame, index: index, count: count, payload: payload, now: 0.002).isEmpty)
        XCTAssertEqual(receive.duplicates, 1)
    }

    func testLaterFramesOnUDPWaitForTheKeyframeStillArrivingOverTCP() {
        var receive = DatagramReceiveBuffer()
        XCTAssertTrue(receive.insert(frame: 2, index: 0, count: 1, payload: Data([2]), now: 0).isEmpty)
        XCTAssertTrue(receive.insert(frame: 3, index: 0, count: 1, payload: Data([3]), now: 0).isEmpty)
        // Until TCP has brought the stream's first frame nothing is released and nothing is asked for.
        XCTAssertTrue(receive.missing(now: 1).isEmpty)
        XCTAssertEqual(receive.insert(frame: 1, bytes: Data([1])).map(\.frame), [1, 2, 3])
        XCTAssertEqual(receive.next, 4)
        // After UDP gives up, the Mac resends over TCP what the iPad already has: ignored.
        XCTAssertTrue(receive.insert(frame: 3, bytes: Data([3])).isEmpty)
        XCTAssertEqual(receive.insert(frame: 4, bytes: Data([4])).map(\.frame), [4])
    }

    func testOnlyTheMissingPiecesAreAskedForAndOnlyAfterAMoment() {
        var receive = DatagramReceiveBuffer(first: 10)
        for index in [0, 1, 4, 5, 7] { _ = receive.insert(frame: 10, index: index, count: 8, payload: Data([UInt8(index)]), now: 0) }
        // Only just arrived: the holes may be plain reordering.
        XCTAssertTrue(receive.missing(now: 0.001).isEmpty)
        // Pieces 2, 3 and 6 lie below a piece that did arrive: asked for after the reordering allowance.
        XCTAssertEqual(receive.missing(now: 0.0025), [.init(frame: 10, range: 2...3), .init(frame: 10, range: 6...6)])
        // Not asked again before an answer could have come back.
        XCTAssertTrue(receive.missing(now: 0.010).isEmpty)
        XCTAssertEqual(receive.missing(now: 0.022).count, 2)
        // A frame whose last pieces never came: asked for once it has stood still.
        for index in 0..<3 { _ = receive.insert(frame: 11, index: index, count: 5, payload: Data([1]), now: 0.030) }
        XCTAssertTrue(receive.missing(now: 0.032).filter { $0.frame == 11 }.isEmpty)
        XCTAssertEqual(receive.missing(now: 0.0345).filter { $0.frame == 11 }, [.init(frame: 11, range: 3...4)])
        // A newer frame arrives: frame 12 was lost whole and is asked for after the reordering allowance.
        _ = receive.insert(frame: 13, index: 0, count: 1, payload: Data([1]), now: 0.040)
        XCTAssertTrue(receive.missing(now: 0.041).filter { $0.frame == 12 }.isEmpty)
        XCTAssertEqual(receive.missing(now: 0.0425).filter { $0.frame == 12 }, [.init(frame: 12, range: nil)])
        // The time an answer takes is learned, so a far-away Mac is not asked twice for the same piece.
        var far = DatagramReceiveBuffer(first: 1)
        _ = far.insert(frame: 1, index: 0, count: 3, payload: Data([1]), now: 0)
        _ = far.insert(frame: 1, index: 2, count: 3, payload: Data([1]), now: 0)
        XCTAssertEqual(far.missing(now: 0.003).count, 1)
        _ = far.insert(frame: 1, index: 1, count: 3, payload: Data([1]), now: 0.083)       // 80 ms later
        XCTAssertGreaterThan(far.nackSpacing, 0.03)
    }

    func testTheSenderResendsOnRequestProbesASilentFrameAndForgetsAcknowledgedOnes() {
        var send = DatagramSendBuffer()
        XCTAssertTrue(send.add(frame: 1, bytes: Data(count: 3_000), now: 0))
        while send.next(budget: 10_000, now: 0) != nil {}
        // Asked at once: the first copy is probably still in flight, so nothing is resent yet.
        send.request([.init(frame: 1, range: 1...1)], now: 0.002)
        XCTAssertNil(send.next(budget: 10_000, now: 0.002))
        send.request([.init(frame: 1, range: 1...1), .init(frame: 99, range: nil)], now: 0.012)
        guard case .data(1, 1, 3, _)? = send.next(budget: 10_000, now: 0.012) else { return XCTFail("piece 1 not resent") }
        XCTAssertNil(send.next(budget: 10_000, now: 0.012))
        XCTAssertEqual(send.piecesResent, 1)
        // Nothing heard about the frame: its last piece goes again, so the iPad learns the frame exists.
        send.probe(now: 0.03); XCTAssertNil(send.next(budget: 10_000, now: 0.03))
        send.probe(now: 0.05)
        guard case .data(1, 2, 3, _)? = send.next(budget: 10_000, now: 0.05) else { return XCTFail("no probe") }
        // The pacing budget is respected.
        XCTAssertTrue(send.add(frame: 2, bytes: Data(count: 2_000), now: 0.05))
        XCTAssertNil(send.next(budget: 500, now: 0.05))
        XCTAssertNotNil(send.next(budget: 1_180, now: 0.05))
        XCTAssertEqual(send.unacknowledged().map(\.frame), [1, 2]); XCTAssertEqual(send.unacknowledged()[1].bytes.count, 2_000)
        send.acknowledge(1); send.acknowledge(2)
        XCTAssertTrue(send.isEmpty); XCTAssertEqual(send.bytesHeld, 0)
        XCTAssertNil(send.next(budget: 10_000, now: 0.06))
    }

    func testTheFirstFrameOfASessionGoesOverTCPHoweverSmallItIs() {
        // The failure of build 38 on the real devices: UDP was up 36 ms after connecting, the opening keyframe of a
        // quiet desktop was about 200 kB, and it went over UDP although the iPad starts the stream on TCP.
        var policy = VideoPathPolicy()
        XCTAssertFalse(policy.useDatagrams(available: true, bytes: 200_000))
        XCTAssertTrue(policy.useDatagrams(available: true, bytes: 26_000))
        // Large frames (a keyframe after returning from the background) stay on TCP; so does everything while UDP is down.
        XCTAssertFalse(policy.useDatagrams(available: true, bytes: 1_500_000))
        XCTAssertFalse(policy.useDatagrams(available: false, bytes: 26_000))
        XCTAssertTrue(policy.useDatagrams(available: true, bytes: VideoPathPolicy.largestDatagramFrame))
        // UDP not up yet when the session starts: the first frames go over TCP anyway, then UDP takes over.
        var later = VideoPathPolicy()
        XCTAssertFalse(later.useDatagrams(available: false, bytes: 1_500_000))
        XCTAssertTrue(later.useDatagrams(available: true, bytes: 26_000))
    }

    func testTheIPadKnowsWhenVideoArrivesBeforeTheStreamHasStarted() {
        var receive = DatagramReceiveBuffer()
        XCTAssertFalse(receive.waitingForStart)
        _ = receive.insert(frame: 1, index: 0, count: 2, payload: Data([1]), now: 0)
        XCTAssertTrue(receive.waitingForStart)
        _ = receive.insert(frame: 1, index: 1, count: 2, payload: Data([2]), now: 0)
        XCTAssertTrue(receive.waitingForStart, "complete, but nothing says the stream starts here")
        // TCP brings the frame (the Mac resends it after being told): the stream starts.
        XCTAssertEqual(receive.insert(frame: 1, bytes: Data([1, 2])).map(\.frame), [1])
        XCTAssertFalse(receive.waitingForStart)
    }

    func testReorderingSmallFramesDoesNotTriggerHeavyLoss() {
        var send = DatagramSendBuffer()
        // 60 fps, three small clean frames followed by a two-piece frame
        // whose first piece arrives after the receiver has asked for it.
        for window in 0..<4 {
            let sent = send.piecesSent, resent = send.piecesResent
            for i in 0..<30 {
                let frame = UInt64(window * 30 + i)
                let now = Double(frame) / 60
                let reordered = frame % 4 == 3
                let bytes = Data(repeating: 1, count: reordered ? 2000 : 500)
                XCTAssertTrue(send.add(frame: frame, bytes: bytes, now: now))
                while send.next(budget: 1200, now: now) != nil {}
                if reordered {
                    send.request([.init(frame: frame, range: 0...0)], now: now + 0.005)
                    _ = send.next(budget: 1200, now: now + 0.005)
                }
                send.acknowledge(frame, now: now + 0.008)
            }
            let copies = send.piecesResent - resent
            XCTAssertEqual(copies, 1)
            XCTAssertLessThan(Double(copies) / Double(send.piecesSent - sent + copies), BitrateController.heavyLoss)
        }
    }

    func testEarlyRepairRequiresRecentFastAcknowledgementsAndOnlyRunsOnce() {
        func sender(_ samples: [Double]) -> DatagramSendBuffer {
            var send = DatagramSendBuffer()
            for delay in samples {
                XCTAssertTrue(send.add(frame: 0, bytes: Data([1]), now: 0))
                _ = send.next(budget: 1200, now: 0)
                send.acknowledge(0, now: delay)
            }
            XCTAssertTrue(send.add(frame: 1, bytes: Data(repeating: 1, count: 2000), now: 0))
            _ = send.next(budget: 1200, now: 0)
            return send
        }
        let fast = [0.006, 0.009, 0.007]
        let hole = DatagramPacket.Missing(frame: 1, range: 0...0)
        for samples in [[], [0.002], fast + [0.055], [0.025, 0.026, 0.024], fast] {
            var send = sender(samples)
            send.request([hole], now: 0.003)
            send.request([.init(frame: 1, range: 1...1)], now: 0.005)
            guard case .data(_, 1, _, _) = send.next(budget: 1200, now: 0.005) else { return XCTFail() }
            send.request([.init(frame: 1, range: nil), .init(frame: 1, range: 0...1)], now: 0.005)
            XCTAssertFalse(send.pending)
            send.request([hole, hole], now: 0.005)
            XCTAssertEqual(send.pending, samples == fast)
            _ = send.next(budget: 1200, now: 0.005)
            if samples == fast {
                for tick in 6...12 {
                    send.request([hole], now: Double(tick) / 1000)
                    XCTAssertFalse(send.pending)
                }
                send.request([hole], now: 0.014)
                XCTAssertTrue(send.pending)
            }
        }
        var burst = sender(fast)
        XCTAssertTrue(burst.add(frame: 2, bytes: Data(repeating: 1, count: 2000), now: 0))
        while burst.next(budget: 1200, now: 0) != nil {}
        burst.request([hole, .init(frame: 2, range: 0...0)], now: 0.005)
        while burst.next(budget: 1200, now: 0.005) != nil {}
        XCTAssertEqual(burst.piecesResent, 1)

        var send = sender(fast)
        _ = send.next(budget: 1200, now: 0)
        send.probe(now: 0.05)
        _ = send.next(budget: 1200, now: 0.05)
        send.request([.init(frame: 1, range: 1...1)], now: 0.055)
        XCTAssertFalse(send.pending)
        XCTAssertEqual(send.piecesProbed, 1)
    }

    func testASlowAcknowledgementIsNotMistakenForLoss() {
        // Through a VPN an acknowledgement takes about 55 ms. Nothing is lost here; no piece may count as resent.
        var send = DatagramSendBuffer()
        var pendingAcks: [(at: Double, frame: UInt64)] = []
        var now = 0.0, frame: UInt64 = 1
        while now < 3 {
            if Int((now * 1_000).rounded()) % 16 == 0 {                       // a frame every 16 ms, one or two pieces
                XCTAssertTrue(send.add(frame: frame, bytes: Data(count: 1_500), now: now))
                pendingAcks.append((now + 0.055, frame)); frame += 1
            }
            for ack in pendingAcks where ack.at <= now { send.acknowledge(ack.frame, now: now) }
            pendingAcks.removeAll { $0.at <= now }
            send.probe(now: now)
            while send.next(budget: 100_000, now: now) != nil {}
            now += 0.001
        }
        XCTAssertEqual(send.acknowledgeTime ?? 0, 0.055, accuracy: 0.004)
        XCTAssertEqual(send.piecesResent, 0, "nothing was asked for again, so nothing counts as loss")
        // Before the first acknowledgement arrived nothing was known, so the first few frames were probed; after that, none.
        XCTAssertLessThan(send.piecesProbed, 8)
        XCTAssertGreaterThan(send.piecesSent, 300)
        // The last few acknowledgements come in; then a frame that really is never acknowledged is still probed, later.
        for ack in pendingAcks { send.acknowledge(ack.frame, now: ack.at) }
        now += 0.1
        XCTAssertTrue(send.isEmpty)
        XCTAssertTrue(send.add(frame: frame, bytes: Data(count: 500), now: now))
        while send.next(budget: 100_000, now: now) != nil {}
        let before = send.piecesProbed
        send.probe(now: now + 0.06); XCTAssertNil(send.next(budget: 100_000, now: now + 0.06))
        send.probe(now: now + 0.12)
        XCTAssertNotNil(send.next(budget: 100_000, now: now + 0.12))
        XCTAssertEqual(send.piecesProbed, before + 1)
        // And a piece the iPad asks for is loss, even if a probe for it was already waiting.
        send.probe(now: now + 0.5)
        send.request([.init(frame: frame, range: 0...0)], now: now + 0.5)
        XCTAssertNotNil(send.next(budget: 100_000, now: now + 0.5))
        XCTAssertEqual(send.piecesResent, 1)
    }

    func testOneLostPieceOfAGroupIsRebuiltFromParityWithoutAsking() {
        var send = DatagramSendBuffer()
        send.parityGroup = 4
        // 6 pieces: groups of 4 and 2; the last piece is short.
        let bytes = Data((0..<(5 * DatagramPacket.payloadSize + 333)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        XCTAssertTrue(send.add(frame: 1, bytes: bytes, now: 0))
        var packets: [DatagramPacket] = []
        while let packet = send.next(budget: 100_000, now: 0) { packets.append(packet) }
        XCTAssertEqual(packets.count, 8)                                       // 6 pieces + 2 parity
        XCTAssertEqual(send.piecesParity, 2)
        for packet in packets { XCTAssertEqual(DatagramPacket(packet.encoded()), packet); XCTAssertLessThanOrEqual(packet.encoded().count, 1_200) }
        // Lose one piece from each group, in turn the short last one and a full one: both come back from parity.
        for lost in [[1, 5], [3, 4], [0, 5]] {
            var receive = DatagramReceiveBuffer(first: 1)
            var out: [(frame: UInt64, bytes: Data)] = []
            for packet in packets {
                switch packet {
                case .data(let frame, let index, let count, let payload) where !lost.contains(index):
                    out += receive.insert(frame: frame, index: index, count: count, payload: payload, now: 0)
                case .parity(let frame, let group, let count, let groupSize, let lastLength, let payload):
                    out += receive.insertParity(frame: frame, group: group, count: count, groupSize: groupSize, lastLength: lastLength, payload: payload, now: 0)
                default: break
                }
            }
            XCTAssertEqual(out.map(\.frame), [1]); XCTAssertEqual(out.first?.bytes, bytes, "lost \(lost)")
            XCTAssertEqual(receive.piecesRebuilt, 2)
            XCTAssertTrue(receive.missing(now: 1).isEmpty)
        }
        // Two pieces of the same group lost: parity cannot help, and the usual question is asked.
        var receive = DatagramReceiveBuffer(first: 1)
        for packet in packets {
            switch packet {
            case .data(let frame, let index, let count, let payload) where index != 1 && index != 2:
                _ = receive.insert(frame: frame, index: index, count: count, payload: payload, now: 0)
            case .parity(let frame, let group, let count, let groupSize, let lastLength, let payload):
                _ = receive.insertParity(frame: frame, group: group, count: count, groupSize: groupSize, lastLength: lastLength, payload: payload, now: 0)
            default: break
            }
        }
        XCTAssertEqual(receive.piecesRebuilt, 0)
        XCTAssertEqual(receive.missing(now: 0.01), [.init(frame: 1, range: 1...2)])
        // Parity arriving before any piece of its frame, and a one-piece frame whose only piece is lost.
        var tiny = DatagramSendBuffer(); tiny.parityGroup = 8
        XCTAssertTrue(tiny.add(frame: 1, bytes: Data([9, 8, 7]), now: 0))
        _ = tiny.next(budget: 10_000, now: 0)                                  // the piece itself: lost
        guard case .parity(let frame, let group, let count, let groupSize, let lastLength, let payload)? = tiny.next(budget: 10_000, now: 0) else { return XCTFail("no parity") }
        var alone = DatagramReceiveBuffer(first: 1)
        XCTAssertEqual(alone.insertParity(frame: frame, group: group, count: count, groupSize: groupSize, lastLength: lastLength, payload: payload, now: 0).first?.bytes, Data([9, 8, 7]))
        XCTAssertNil(DatagramPacket(Data([5, 0, 0, 0, 0, 0, 0, 0, 1, 0, 9, 0, 2, 4, 0, 5, 1])))     // group 9 of a 2-piece frame
    }

    func testParityIsOnlySentWhereAskingAgainIsSlow() {
        var policy = ParityPolicy()
        XCTAssertNil(policy.update(acknowledgeTime: nil, resentShare: 0))
        // Home Wi-Fi: an answer comes back in a few milliseconds; asking again is as good.
        XCTAssertNil(policy.update(acknowledgeTime: 0.012, resentShare: 0.02))
        // Through the VPN (about 55 ms): one parity packet per 8 pieces, per 4 when a lot is being lost.
        XCTAssertEqual(policy.update(acknowledgeTime: 0.055, resentShare: 0), 8)
        XCTAssertEqual(policy.update(acknowledgeTime: 0.055, resentShare: 0.05), 4)
        XCTAssertEqual(policy.update(acknowledgeTime: 0.055, resentShare: 0.02), 4, "stays until loss is clearly lower")
        XCTAssertEqual(policy.update(acknowledgeTime: 0.055, resentShare: 0.01), 8)
        // A link near the line does not flap: on above 40 ms, off below 28 ms.
        XCTAssertEqual(policy.update(acknowledgeTime: 0.033, resentShare: 0), 8)
        XCTAssertNil(policy.update(acknowledgeTime: 0.020, resentShare: 0))
        XCTAssertNil(policy.update(acknowledgeTime: 0.033, resentShare: 0))
    }

    func testThroughAVPNParityHidesMostLossesAtASmallCost() {
        var plain = (sent: 0, resent: 0, parity: 0, rebuilt: 0), protected = plain
        let without = simulate(loss: 0.02, oneWay: 0.023, counts: &plain)
        let with8 = simulate(loss: 0.02, oneWay: 0.023, parity: 8, counts: &protected)
        func line(_ name: String, _ values: [Double], _ c: (sent: Int, resent: Int, parity: Int, rebuilt: Int)) {
            print(String(format: "UDP simulation, 2%% loss, 46 ms round trip, %@: median %.1f ms, 99th %.1f ms, worst %.1f ms | asked again for %d pieces, rebuilt %d, parity overhead %.0f%%",
                         name, percentile(values, 0.5), percentile(values, 0.99), values.max()!, c.resent, c.rebuilt, Double(c.parity) / Double(max(1, c.sent)) * 100))
        }
        line("no parity", without, plain); line("parity per 8", with8, protected)
        XCTAssertEqual(plain.parity, 0)
        XCTAssertGreaterThan(protected.rebuilt, protected.resent * 2, "most losses should be rebuilt, not asked for")
        XCTAssertLessThan(percentile(with8, 0.5), percentile(without, 0.5) * 0.7)
        XCTAssertLessThan(Double(protected.parity) / Double(protected.sent), 0.22)
    }

    func testPacingSpreadsAKeyframeButNotAnOrdinaryFrame() {
        var pacer = DatagramPacer()
        XCTAssertEqual(DatagramPacer.rate(forBitrate: 25_000_000), 150_000_000)
        XCTAssertEqual(DatagramPacer.rate(forBitrate: 1_500_000), 30_000_000)
        // A 26 kB frame fits the allowance and leaves in one go.
        XCTAssertGreaterThanOrEqual(pacer.refill(rate: 150_000_000, now: 0), 26_000)
        pacer.spend(96_000)
        XCTAssertEqual(pacer.refill(rate: 150_000_000, now: 0), 0)
        // 1 ms at 150 Mbps is 18,750 bytes.
        XCTAssertEqual(pacer.refill(rate: 150_000_000, now: 0.001), 18_750)
        XCTAssertEqual(pacer.wait(for: 20_000, rate: 150_000_000), 1_250.0 * 8 / 150_000_000, accuracy: 1e-9)
        XCTAssertEqual(pacer.refill(rate: 150_000_000, now: 10), 96_000)
    }

    /// One simulated stream: 120 frames a second for `seconds`, over a link that delays each datagram by `oneWay`
    /// (plus jitter) and loses it with `loss` probability (and everything during `outage`). Returns how long each
    /// frame took from "encoded" to "ready for the decoder", in milliseconds.
    private func simulate(loss: Double, oneWay: Double = 0.0025, outage: ClosedRange<Double>? = nil, seconds: Double = 8, seed: UInt64 = 42,
                          keyframeAt: UInt64? = nil, nackEvery: Double = 0.002, parity: Int? = nil, counts: UnsafeMutablePointer<(sent: Int, resent: Int, parity: Int, rebuilt: Int)>? = nil) -> [Double] {
        var lottery = Lottery(state: seed)
        var send = DatagramSendBuffer(), receive = DatagramReceiveBuffer(first: 1), pacer = DatagramPacer()
        send.parityGroup = parity
        var toReceiver: [(at: Double, packet: DatagramPacket)] = [], toSender: [(at: Double, packet: DatagramPacket)] = []
        var acks: [(at: Double, frame: UInt64)] = []
        var encodedAt: [UInt64: Double] = [:], latency: [Double] = []
        var delivered: [UInt64] = []
        let step = 0.0005, rate = DatagramPacer.rate(forBitrate: 25_000_000)
        var now = 0.0, nextFrame: UInt64 = 1, nextFrameAt = 0.0, nextNackCheck = 0.0
        func lost(_ time: Double, _ lottery: inout Lottery) -> Bool { (outage?.contains(time) ?? false) || lottery.chance(loss) }
        while now < seconds + 2 {
            if now >= nextFrameAt, now < seconds {
                // Ordinary frames average about 26 kB at 25 Mbps. (The megabyte keyframe that opens a session goes
                // over TCP before UDP takes over; `testAKeyframeIsSpreadOutAndStillArrives` covers one on UDP.)
                let size = keyframeAt == nextFrame ? 1_500_000 : 8_000 + Int(lottery.next() % 36_000)
                XCTAssertTrue(send.add(frame: nextFrame, bytes: Data(repeating: UInt8(truncatingIfNeeded: nextFrame), count: size), now: now))
                encodedAt[nextFrame] = now; nextFrame += 1; nextFrameAt += 1.0 / 120
            }
            for ack in acks where ack.at <= now { send.acknowledge(ack.frame, now: now) }
            acks.removeAll { $0.at <= now }
            for item in toSender where item.at <= now { if case .nack(let missing) = item.packet { send.request(missing, now: now) } }
            toSender.removeAll { $0.at <= now }
            send.probe(now: now)
            var budget = pacer.refill(rate: rate, now: now)
            while let packet = send.next(budget: budget, now: now) {
                let bytes = packet.encoded().count
                pacer.spend(bytes); budget -= bytes
                if !lost(now, &lottery) { toReceiver.append((now + oneWay + Double(lottery.next() % 1_000) / 1_000_000, packet)) }
            }
            for item in toReceiver where item.at <= now {
                let ready: [(frame: UInt64, bytes: Data)]
                switch item.packet {
                case .data(let frame, let index, let count, let payload):
                    ready = receive.insert(frame: frame, index: index, count: count, payload: payload, now: now)
                case .parity(let frame, let group, let count, let groupSize, let lastLength, let payload):
                    ready = receive.insertParity(frame: frame, group: group, count: count, groupSize: groupSize, lastLength: lastLength, payload: payload, now: now)
                default: continue
                }
                for ready in ready {
                    delivered.append(ready.frame)
                    XCTAssertEqual(ready.bytes.first, UInt8(truncatingIfNeeded: ready.frame))
                    XCTAssertEqual(ready.bytes.last, UInt8(truncatingIfNeeded: ready.frame))
                    latency.append((now - encodedAt[ready.frame]!) * 1_000)
                    acks.append((now + oneWay, ready.frame))              // acknowledgements travel on the TCP control channel
                }
            }
            toReceiver.removeAll { $0.at <= now }
            if now >= nextNackCheck {
                nextNackCheck = now + nackEvery
                let missing = receive.missing(now: now)
                if !missing.isEmpty, !lost(now, &lottery) { toSender.append((now + oneWay, .nack(missing))) }
            }
            now += step
        }
        XCTAssertEqual(delivered, Array(1..<nextFrame), "every frame must arrive, once, in order")
        XCTAssertTrue(send.isEmpty)
        counts?.pointee = (send.piecesSent, send.piecesResent, send.piecesParity, receive.piecesRebuilt)
        return latency
    }
    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted(); return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    func testACleanLinkAddsOnlyTheTripItself() {
        let latency = simulate(loss: 0)
        XCTAssertLessThan(percentile(latency, 0.5), 5); XCTAssertLessThan(latency.max()!, 12)
    }

    func testAKeyframeIsSpreadOutAndStillArrives() {
        // A megabyte keyframe mid-stream (return from the background): paced over tens of milliseconds, the frames
        // behind it wait their turn, and the stream is back to normal straight after.
        let latency = simulate(loss: 0.01, seconds: 4, keyframeAt: 240)
        XCTAssertLessThan(latency.max()!, 220)
        XCTAssertLessThan(percentile(Array(latency.suffix(200)), 0.5), 8)
    }

    func testLostPacketsCostAboutOneRoundTripNotAStall() {
        for (loss, limit99) in [(0.001, 20.0), (0.01, 30.0), (0.05, 45.0)] {
            let latency = simulate(loss: loss)
            let median = percentile(latency, 0.5), high = percentile(latency, 0.99), worst = latency.max()!
            print(String(format: "UDP simulation, %.1f%% loss, 5 ms round trip: median %.1f ms, 99th %.1f ms, worst %.1f ms over %d frames",
                         loss * 100, median, high, worst, latency.count))
            XCTAssertLessThan(median, loss > 0.02 ? 16 : 8); XCTAssertLessThan(high, limit99); XCTAssertLessThan(worst, 150)
        }
    }

    func testAWideAreaLinkAndAShortOutageRecoverWithoutLosingAFrame() {
        // 40 ms round trip, 2 % loss (a VPN away from home).
        let far = simulate(loss: 0.02, oneWay: 0.020)
        print(String(format: "UDP simulation, 2%% loss, 40 ms round trip: median %.1f ms, 99th %.1f ms, worst %.1f ms",
                     percentile(far, 0.5), percentile(far, 0.99), far.max()!))
        XCTAssertLessThan(percentile(far, 0.99), 220)
        // The link is dead for 60 ms (a Wi-Fi channel hop): everything sent then is lost, and all of it comes back.
        let hop = simulate(loss: 0, outage: 3.0...3.06)
        print(String(format: "UDP simulation, 60 ms outage: worst frame %.1f ms late, 99th %.1f ms", hop.max()!, percentile(hop, 0.99)))
        XCTAssertLessThan(hop.max()!, 160)
    }
}

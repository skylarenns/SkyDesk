import XCTest
@testable import SkyDeskCore

final class VideoGateTests: XCTestCase {
    private let failure: Result<Int, Error> = .failure(NSError(domain: "decode", code: 1))

    func testPauseDrainAndLateCompletions() throws {
        let gate = VideoGate()
        let tickets = try (0..<4).map { _ in try XCTUnwrap(gate.admit(keyframe: false)) }
        gate.pause()
        XCTAssertNil(gate.admit(keyframe: true))
        let acks = expectation(description: "All discarded frames acknowledged")
        acks.expectedFulfillmentCount = tickets.count
        @Sendable func discard(_ index: Int, _ result: Result<Int, Error>) {
            gate.complete(tickets[index], result, publish: { _ in XCTFail("stale image") },
                          close: { _ in XCTFail("stale failure") }, ack: { acks.fulfill() })
        }
        discard(0, .success(1))
        gate.resume {
            let drained = DispatchSemaphore(value: 0)
            let error = failure
            DispatchQueue.global().async {
                discard(1, error)
                drained.signal()
            }
            XCTAssertEqual(drained.wait(timeout: .now() + 2), .success)
        }
        XCTAssertNil(gate.admit(keyframe: false))
        XCTAssertNotNil(gate.admit(keyframe: true))
        discard(2, failure)
        discard(3, .success(2))
        wait(for: [acks], timeout: 2)
        XCTAssertNotNil(gate.admit(keyframe: false))
    }

    func testCurrentResultsAfterRepeatedPause() throws {
        let gate = VideoGate()
        for _ in 0..<100 {
            gate.pause()
            gate.resume {}
            XCTAssertNil(gate.admit(keyframe: false))
            let key = try XCTUnwrap(gate.admit(keyframe: true))
            let delta = try XCTUnwrap(gate.admit(keyframe: false))
            var actions = [String]()
            for (ticket, result) in [(key, .success(42)), (delta, failure)] {
                gate.complete(ticket, result, publish: { actions.append(String($0)) },
                              close: { _ in actions.append("close") }, ack: { actions.append("ack") })
            }
            XCTAssertEqual(actions, ["42", "ack", "close"])
        }
    }
}

import XCTest
@testable import SkyDeskCore

final class CloseFailureTests: XCTestCase {
    func testStalledSendClosesOnceWithCompleteCleanupAndOrderedHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("source")
        try Data([1]).write(to: file)
        for count in [1, 2, 20, 21, 10_000] {
            let queue = DispatchQueue(label: "test.close")
            let engine = FileTransferEngine(directory: directory, queue: queue)
            let names = (0..<count).map { "file-\($0)" }
            var active: [FileTransferEngine.Progress] = []
            var batches = 0
            var reply: ((Bool) -> Void)?
            engine.sendPacket = { _, done in reply = done }
            engine.onProgress = { row in
                XCTAssertEqual(row.state, .active)
                active.insert(row, at: 0)
            }
            engine.onCloseFailures = { failures, cleanup in
                batches += 1
                XCTAssertEqual(cleanup, names)
                let rows = failures.applying(to: active)
                XCTAssertEqual(rows.map(\.name), Array((["incoming"] + names).suffix(20).reversed()))
                XCTAssertTrue(rows.allSatisfy { $0.state == .failed("offline") })
                if count < 20 {
                    XCTAssertEqual(rows.suffix(2).map(\.id), active.map(\.id))
                }
            }
            engine.handle(try .control(.file(FileEvent(kind: .offer, id: UUID(), name: "incoming", size: 1))))
            for name in names { engine.send(fileAt: file, name: name) }
            engine.close(reason: "offline")
            engine.close(reason: "again")
            queue.sync {
                XCTAssertNotNil(reply)
                reply?(false)
            }
            queue.sync { XCTAssertEqual(batches, 1) }
        }
    }

    func testDefaultClientStillGetsEachFailureInOrder() throws {
        let queue = DispatchQueue(label: "test.legacy")
        let file = URL(fileURLWithPath: #filePath)
        let engine = FileTransferEngine(directory: file.deletingLastPathComponent(), queue: queue)
        engine.sendPacket = { _, _ in }
        var failed: [String] = []
        engine.onProgress = { if case .failed = $0.state { failed.append($0.name) } }
        for name in ["first", "second", "third"] { engine.send(fileAt: file, name: name) }
        engine.close(reason: "offline")
        queue.sync { XCTAssertEqual(failed, ["first", "second", "third"]) }
    }

    func testDiscardRemovesEvenHiddenRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = (0..<50).map { "file-\($0)" }
        for name in names + ["keep"] { try Data().write(to: directory.appendingPathComponent(name)) }
        FileStaging.discard(names: names, in: directory)
        let drained = expectation(description: "outbox drained")
        FileStaging().stage([], in: directory) { _, _ in drained.fulfill() }
        wait(for: [drained], timeout: 5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["keep"])
    }
}

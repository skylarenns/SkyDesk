import XCTest
@testable import SkyDeskCore

final class FileStagingTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var outbox: URL { root.appendingPathComponent("out") }
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    @MainActor func testSlowProviderDisconnectAndReconnect() async throws {
        let old = FileStaging()
        let started = expectation(description: "worker copying")
        let release = DispatchSemaphore(value: 0)
        let input = root.appendingPathComponent("source")
        try Data([1]).write(to: input)
        old.stage([input, input], in: outbox, copy: { source, target in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            try FileManager.default.copyItem(at: source, to: target)
        }) { _, _ in XCTFail("stale delivery") }
        await fulfillment(of: [started], timeout: 5)
        old.cancel()
        let next = FileStaging()
        release.signal()
        old.stage([input], in: outbox) { _, _ in XCTFail("late provider callback") }
        let ready = expectation(description: "new connection")
        next.stage([input], in: outbox) { files, _ in
            XCTAssertEqual(files.count, 1)
            next.stage([], in: self.outbox) { _, _ in
                XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: self.outbox.path), files.map(\.lastPathComponent))
                ready.fulfill()
            }
        }
        await fulfillment(of: [ready], timeout: 5)
    }

    @MainActor func testOfflineOrderingErrorsDropLifetimeAndCancellation() async throws {
        let session = FileStaging()
        let drop = root.appendingPathComponent("drop")
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        let source = drop.appendingPathComponent("test.txt")
        try Data([42]).write(to: source)
        let done = expectation(description: "cleanup")
        session.stage([source, root.appendingPathComponent("missing"), source], in: outbox, temporaryDirectories: [drop]) { files, failure in
            XCTAssertTrue(failure?.contains("missing") == true)
            session.enqueue(files)
        }
        session.stage([], in: outbox) { _, _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: drop.path))
            let queued = session.drain()
            XCTAssertEqual(queued.map(\.lastPathComponent), ["test.txt", "test 2.txt"])
            XCTAssertTrue(session.drain().isEmpty)
            for file in queued { XCTAssertEqual(try? Data(contentsOf: file), Data([42])) }
            session.enqueue(queued)
            session.cancel()
            XCTAssertTrue(session.waiting.isEmpty)
            FileStaging().stage([], in: self.outbox) { _, _ in
                XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: self.outbox.path), [])
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testBatchSuffixesRespectHolesFailuresAndInterleavedNames() async throws {
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        for name in ["🎵.txt", "🎵 3.txt"] {
            try Data([1]).write(to: outbox.appendingPathComponent(name))
        }
        let source = root.appendingPathComponent("🎵.txt")
        let numbered = root.appendingPathComponent("🎵 4.txt")
        let missing = root.appendingPathComponent("missing/🎵.txt")
        for file in [source, numbered] { try Data([2]).write(to: file) }
        let done = expectation(description: "suffixes")
        let session = FileStaging()
        session.stage([source, numbered, missing, source, source], in: outbox) { files, failure in
            XCTAssertNotNil(failure)
            XCTAssertEqual(files.map(\.lastPathComponent), ["🎵 2.txt", "🎵 4.txt", "🎵 5.txt", "🎵 6.txt"])
            FileStaging.discard([files[0]])
            session.stage([source], in: self.outbox) { files, failure in
                XCTAssertNil(failure)
                XCTAssertEqual(files.first?.lastPathComponent, "🎵 2.txt")
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 5)
    }

    func testSuffixLimit() throws {
        let last = try FileNames.availableURL(sanitized: "x", in: outbox, startingAt: 10_000)
        XCTAssertEqual(last.url.lastPathComponent, "x 10000")
        XCTAssertThrowsError(try FileNames.availableURL(sanitized: "x", in: outbox, startingAt: last.index + 1))
    }

    @MainActor func testLargeBatch() async throws {
        let inputs = (0..<2000).map { root.appendingPathComponent("file-\($0)") }
        let payload = Data(repeating: 1, count: 65536)
        for file in inputs { try payload.write(to: file) }
        let done = expectation(description: "ordered batch")
        let start = Date()
        FileStaging().stage(inputs, in: outbox) { files, error in
            print("2000 files total ms", -start.timeIntervalSinceNow * 1000)
            XCTAssertNil(error)
            XCTAssertEqual(files.map(\.lastPathComponent), inputs.map(\.lastPathComponent))
            done.fulfill()
        }
        print("2000 files main submission ms", -start.timeIntervalSinceNow * 1000)
        await fulfillment(of: [done], timeout: 30)
    }
}

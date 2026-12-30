import XCTest
@testable import SkyDeskCore

final class FileTransferTrackingTests: XCTestCase {
    func testLongSessionReleasesTrackingAndSendsCompletionOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("source")
        try Data([1]).write(to: file)
        let queue = DispatchQueue(label: "transfer.tracking")
        let engine = FileTransferEngine(directory: directory, queue: queue)
        let finished = DispatchSemaphore(value: 0)
        var completions = 0
        engine.sendPacket = { [weak engine] packet, reply in
            let chunk = try! FileChunk(packet: packet)
            reply(true)
            engine?.handle(try! .control(.file(FileEvent(kind: .ack, id: chunk.id, bytes: 1))))
        }
        engine.sendMessage = { [weak engine] message in
            guard case .file(let event) = message, event.kind == .complete else { return }
            completions += 1
            engine?.handle(try! .control(.file(FileEvent(kind: .ack, id: event.id, bytes: 1))))
            let result: FileEvent.Kind = completions.isMultiple(of: 2) ? .saved : .failed
            engine?.handle(try! .control(.file(FileEvent(kind: result, id: event.id))))
        }
        engine.onProgress = { progress in
            if progress.outgoing && progress.state != .active { finished.signal() }
        }
        for index in 1...256 {
            let id = UUID()
            engine.handle(try .control(.file(FileEvent(kind: .offer, id: id, name: "in-\(index)", size: 1))))
            engine.handle(FileChunk(id: id, offset: 0, data: Data([1])).packet())
            engine.handle(try .control(.file(FileEvent(kind: index.isMultiple(of: 2) ? .complete : .failed, id: id))))
            engine.send(fileAt: file)
            guard finished.wait(timeout: .now() + 3) == .success else { return XCTFail("Transfer stalled") }
        }
        queue.sync {
            XCTAssertEqual(completions, 256)
            XCTAssertEqual(engine.trackingEntryCount, 0)
        }
        let id = UUID()
        engine.handle(try .control(.file(FileEvent(kind: .offer, id: id, name: "pending", size: 1))))
        engine.handle(FileChunk(id: id, offset: 0, data: Data([1])).packet())
        queue.sync { XCTAssertEqual(engine.trackingEntryCount, 1) }
        engine.close(reason: "Disconnected")
        queue.sync { XCTAssertEqual(engine.trackingEntryCount, 0) }
    }
}

extension FileTransferTrackingTests {
    func testMissingBatchDrainsInOrderAndResumesAtSentinel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("source")
        try Data().write(to: file)
        let queue = DispatchQueue(label: "transfer.batch")
        let engine = FileTransferEngine(directory: directory, queue: queue)
        defer { engine.close(reason: "done"); queue.sync {} }
        var offers = [FileEvent]()
        var failures = [String]()
        var saved = [String]()
        engine.sendMessage = { message in
            if case .file(let event) = message, event.kind == .offer { offers.append(event) }
        }
        engine.onProgress = { progress in
            switch progress.state {
            case .failed: failures.append(progress.name)
            case .saved: saved.append(progress.name)
            case .active: break
            }
        }
        let names = (0..<10_000).map { "missing-\($0)" }
        engine.send(fileAt: file, name: "first")
        for name in names { engine.send(fileAt: directory.appendingPathComponent(name, isDirectory: false)) }
        engine.send(fileAt: file, name: "sentinel")
        engine.send(fileAt: file, name: "last")
        for (index, name) in ["first", "sentinel", "last"].enumerated() {
            let offer = try queue.sync {
                XCTAssertEqual(offers.count, index + 1)
                XCTAssertEqual(failures, index == 0 ? [] : names)
                return try XCTUnwrap(offers.last)
            }
            XCTAssertEqual(offer.name, name)
            engine.handle(try .control(.file(FileEvent(kind: .saved, id: offer.id))))
        }
        queue.sync {
            XCTAssertEqual(saved, ["first", "sentinel", "last"])
            XCTAssertEqual(failures, names)
            XCTAssertEqual(offers.count, 3)
        }
    }
}

extension FileTransferTrackingTests {
    func testCloseFailsOnlyActiveAndQueuedFilesInOrderAcrossBatches() throws {
        let directory = FileManager.default.temporaryDirectory
        let file = directory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = DispatchQueue(label: "transfer.fifo")
        let engine = FileTransferEngine(directory: directory, queue: queue)
        var offers = [FileEvent]()
        var failures = [String]()
        engine.sendMessage = { message in
            if case .file(let event) = message, event.kind == .offer { offers.append(event) }
        }
        engine.onProgress = { progress in
            if case .failed = progress.state { failures.append(progress.name) }
        }
        for name in ["a", "b", "c", "d", "e"] { engine.send(fileAt: file, name: name) }
        for name in ["a", "b"] {
            let offer = try queue.sync { try XCTUnwrap(offers.last) }
            XCTAssertEqual(offer.name, name)
            engine.handle(try .control(.file(FileEvent(kind: .saved, id: offer.id))))
            if name == "a" { engine.send(fileAt: file, name: "f") }
        }
        engine.close(reason: "offline")
        queue.sync {
            XCTAssertEqual(offers.compactMap(\.name), ["a", "b", "c"])
            XCTAssertEqual(failures, ["c", "d", "e", "f"])
        }
    }
}

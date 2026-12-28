import XCTest
@testable import SkyDeskCore

final class MetricsLogTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { directory.appendingPathComponent("test.log") }
    private var previous: URL { directory.appendingPathComponent("test.previous.log") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testLiveRotationAtByteBoundary() throws {
        // Timestamp, space and newline take 25 bytes. Include a multibyte character.
        try Data(repeating: 65, count: 4_000_000 - 27).write(to: url)
        try Data("older".utf8).write(to: previous)
        let log = MetricsLog(url: url)
        log.append("é")
        log.flush()
        let full = try Data(contentsOf: url)
        XCTAssertEqual(full.count, 4_000_000)
        log.append("next")
        log.flush()
        XCTAssertTrue(try Data(contentsOf: previous) == full)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasSuffix(" next\n"))
        XCTAssertLessThan(try Data(contentsOf: url).count, 100)
    }

    func testRestartAppendsAndSkipsOversizedRecord() throws {
        let first = MetricsLog(url: url)
        first.append("first")
        first.flush()
        let original = try Data(contentsOf: url)
        let restarted = MetricsLog(url: url)
        restarted.append(String(repeating: "x", count: 4_000_000))
        restarted.append("second")
        restarted.flush()
        let result = try Data(contentsOf: url)
        XCTAssertTrue(result.starts(with: original))
        XCTAssertEqual(result.count, original.count + 31)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
    }

    func testFailedRotationPreservesFilesAndRetriesWithOversizedLegacyLog() throws {
        let legacy = Data(repeating: 65, count: 4_000_001)
        try legacy.write(to: url)
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: false)
        let log = MetricsLog(url: url)
        log.append("blocked")
        log.flush()
        XCTAssertTrue(try Data(contentsOf: url) == legacy)
        XCTAssertTrue(try previous.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        try FileManager.default.removeItem(at: previous)
        log.append("recovered")
        log.flush()
        XCTAssertTrue(try Data(contentsOf: previous) == legacy)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasSuffix(" recovered\n"))
    }
}

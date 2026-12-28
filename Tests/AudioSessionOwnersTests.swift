import XCTest
@testable import SkyDeskCore

final class AudioSessionOwnersTests: XCTestCase {
    func testReconnectBeforeOldStopAndDuplicateClose() throws {
        for role in [AudioSessionOwner.Role.playback, .microphone] {
            var owners = AudioSessionOwners()
            let old = AudioSessionOwner(role), replacement = AudioSessionOwner(role)
            try owners.acquire(old)
            try owners.acquire(replacement)
            old.stop()
            XCTAssertFalse(owners.release(old))
            XCTAssertFalse(owners.release(old))
            XCTAssertTrue(owners.playing || owners.recording)
            XCTAssertTrue(owners.release(replacement))
            XCTAssertFalse(owners.playing || owners.recording)
        }
    }

    func testLateStartAfterToggleOffCannotReacquire() throws {
        var owners = AudioSessionOwners()
        let mic = AudioSessionOwner(.microphone)
        mic.stop()
        XCTAssertThrowsError(try owners.acquire(mic))
        XCTAssertFalse(owners.recording)
        XCTAssertFalse(owners.release(mic))
    }

    func testInterruptionRebuildAndSharedCategory() throws {
        var owners = AudioSessionOwners()
        let player = AudioSessionOwner(.playback), mic = AudioSessionOwner(.microphone)
        try owners.acquire(player)
        try owners.acquire(mic)
        try owners.acquire(mic)
        XCTAssertTrue(owners.release(mic))
        XCTAssertTrue(owners.playing)
        XCTAssertFalse(owners.recording)
        try owners.acquire(mic)
        XCTAssertFalse(owners.release(player))
        XCTAssertTrue(owners.recording)
        XCTAssertTrue(owners.release(mic))
    }
}

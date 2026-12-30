#if os(macOS)
import XCTest
@testable import SkyDeskCore

final class EncoderPreparationTests: XCTestCase {
    private func settings(_ width: Int = 1280, _ height: Int = 720, _ fps: Int = 60,
                          _ bitrate: Int = 25_000_000, latency: Bool = false,
                          full: Bool = false, fast: Bool = true) -> EncoderSettings {
        EncoderSettings(width: width, height: height, fps: fps, bitrate: bitrate,
                        lowLatencyRateControl: latency, chroma444: full, preferSpeed: fast)
    }

    func testOnlyExactMatchCanReuseSession() async throws {
        let original = settings()
        guard let ready = await original.prepare() else { throw XCTSkip("Hardware HEVC unavailable") }
        XCTAssertNotNil(ready.matching(original))
        for changed in [settings(1920), settings(1280, 800), settings(1280, 720, 30),
                        settings(1280, 720, 60, 20_000_000), settings(latency: true),
                        settings(full: true), settings(fast: false)] {
            XCTAssertNil(ready.matching(changed))
        }
        let next = await original.prepare()
        XCTAssertFalse(ready.matching(original) === next?.matching(original))
    }

    func testInvalidOrCancelledPreparationReturnsNothing() async {
        let invalid = await settings(1279).prepare()
        XCTAssertNil(invalid)
        let original = settings()
        let disconnected = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await original.prepare()
        }
        let result = await disconnected.value
        XCTAssertNil(result)
    }
}
#endif

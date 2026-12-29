#if os(macOS)
struct EncoderSettings: Equatable, Sendable {
    let width, height, fps, bitrate: Int
    let lowLatencyRateControl, chroma444, preferSpeed: Bool

    func makeEncoder() throws -> HEVCEncoder {
        try HEVCEncoder(width: width, height: height, fps: fps, bitrate: bitrate,
                        lowLatencyRateControl: lowLatencyRateControl, chroma444: chroma444, preferSpeed: preferSpeed)
    }

    // Called by a structured child task. Only immutable settings cross into the worker.
    func prepare() async -> PreparedEncoder? {
        guard !Task.isCancelled else { return nil }
        do {
            try StreamInfo(width: width, height: height, fps: fps, bitrate: bitrate,
                           displayName: "", inputEnabled: false).validate()
            let encoder = try makeEncoder()
            guard !Task.isCancelled else { return nil }
            return PreparedEncoder(settings: self, encoder: encoder)
        } catch {
            // The normal capture path retries after display validation, including its 4:4:4 fallback.
            return nil
        }
    }
}

// The worker hands off an unused session once and never calls it again.
struct PreparedEncoder: @unchecked Sendable {
    fileprivate let settings: EncoderSettings
    fileprivate let encoder: HEVCEncoder

    func matching(_ requested: EncoderSettings) -> HEVCEncoder? {
        settings == requested ? encoder : nil
    }
}
#endif

import Accelerate
import AVFoundation

enum AudioCaptureLevel {
    static func isAudible(_ buffer: AVAudioPCMBuffer) -> Bool {
        peak(buffer) > 0.001
    }

    static func peak(_ buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.format.commonFormat == .pcmFormatFloat32, let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        // Interleaved channels share one contiguous plane. The stereo tap otherwise supplies two.
        let channels = Int(buffer.format.channelCount)
        let planes = buffer.format.isInterleaved ? 1 : channels
        let samples = vDSP_Length(Int(buffer.frameLength) * buffer.stride)
        var peak: Float = 0
        for plane in 0..<planes {
            var value: Float = 0
            vDSP_maxmgv(data[plane], 1, &value, samples)
            peak = max(peak, value)
        }
        return peak
    }
}

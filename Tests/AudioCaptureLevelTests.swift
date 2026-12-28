import AVFoundation
import XCTest
@testable import SkyDeskCore

final class AudioCaptureLevelTests: XCTestCase {
    func testStereoLayouts() {
        for interleaved in [false, true] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: 2, interleaved: interleaved)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128)!
            buffer.frameLength = 128
            let data = buffer.floatChannelData!
            for channel in 0..<2 {
                for frame in 0..<128 { data[channel][frame * buffer.stride] = 0 }
            }
            XCTAssertFalse(AudioCaptureLevel.isAudible(buffer))
            let last = 127 * buffer.stride
            for channel in 0..<2 {
                data[channel][last] = -0.001
                XCTAssertFalse(AudioCaptureLevel.isAudible(buffer))
                data[channel][last] = -0.0011
                XCTAssertTrue(AudioCaptureLevel.isAudible(buffer))
                data[channel][last] = 0
            }
            data[0][last] = 0.25
            data[1][last] = -0.75
            XCTAssertEqual(AudioCaptureLevel.peak(buffer), 0.75)
            buffer.frameLength = 127
            XCTAssertEqual(AudioCaptureLevel.peak(buffer), 0)
            buffer.frameLength = 0
            XCTAssertEqual(AudioCaptureLevel.peak(buffer), 0)
        }
    }

    func testMonoAndUnsupportedFormats() {
        for type in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatFloat64, .pcmFormatInt16, .pcmFormatInt32] {
            let format = AVAudioFormat(commonFormat: type, sampleRate: 44100, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
            buffer.frameLength = 1
            memset(buffer.mutableAudioBufferList.pointee.mBuffers.mData!, 0x3f, Int(format.streamDescription.pointee.mBytesPerFrame))
            XCTAssertEqual(AudioCaptureLevel.isAudible(buffer), type == .pcmFormatFloat32)
        }
    }
}

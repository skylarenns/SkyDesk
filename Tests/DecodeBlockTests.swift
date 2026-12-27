import XCTest
import CoreMedia
@testable import SkyDeskCore

final class DecodeBlockTests: XCTestCase {
    func testBlockOwnsOnlyUntilRelease() throws {
        weak var owner: NSData?
        var block: CMBlockBuffer? = try autoreleasepool {
            let storage = NSData(data: Data(repeating: 42, count: 65536))
            owner = storage
            return try HEVCDecoder.decodeBlock(storage)
        }
        XCTAssertNotNil(owner)
        XCTAssertEqual(block.map(CMBlockBufferGetDataLength), 65536)
        block = nil
        XCTAssertNil(owner)
        XCTAssertThrowsError(try HEVCDecoder.decodeBlock(NSData()))
    }

    func testSubrangeSurvivesPacketMutationAndRelease() throws {
        for size in [1, 4096, 1 << 20] {
            let payload = Data(repeating: 77, count: size)
            let block = try autoreleasepool {
                let encoded = try VideoFrame(sequence: 8, captureTime: 9, encodeTime: 10,
                    keyframe: true, afterIdle: true, parameterSets: [Data([1]), Data([2]), Data([3])],
                    bytes: payload).encoded()
                var packet = (Data(repeating: 0, count: 32) + encoded + Data([99])).dropFirst(32).dropLast()
                let parsed = try VideoFrame(data: packet)
                XCTAssertEqual(parsed.bytes.startIndex, 0)
                XCTAssertEqual(try parsed.encoded(), encoded)
                let frame = try VideoFrame(data: packet, forDecode: true)
                XCTAssertEqual(try frame.encoded(), encoded)
                XCTAssertThrowsError(try VideoFrame(data: packet.dropLast(size), forDecode: true))
                let result = try HEVCDecoder.decodeBlock(frame.bytes as NSData)
                packet[packet.endIndex - 1] = 0
                return result
            }
            XCTAssertEqual(CMBlockBufferGetDataLength(block), size)
            var copy = Data(count: size)
            let status = copy.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            XCTAssertEqual(copy, payload)
        }
    }
}

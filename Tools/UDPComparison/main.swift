// Run scripts/compare-udp.sh to compare observable behavior with the pre-optimization receiver.
import Foundation
import CryptoKit

typealias Buffer = DatagramReceiveBuffer
let size = DatagramPacket.payloadSize
func trace(seed: UInt64) {
    var state = seed
    func draw(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 32) % limit
    }
    var buffer = Buffer()
    var saved = buffer
    for step in 0..<2000 {
        let now = Double(step) * 0.003
        let frame = (buffer.next ?? 1) + UInt64(draw(12))
        let count = 9
        let index = draw(count)
        let payload = Data(repeating: UInt8(draw(256)), count: index == 8 ? 31 : size)
        var ready: [(frame: UInt64, bytes: Data)] = []
        let action = draw(32)
        switch action {
        case 0: saved = buffer
        case 1: swap(&buffer, &saved)
        case 2 where step.isMultiple(of: 7): buffer = Buffer()
        case 3...5: ready = buffer.insert(frame: buffer.next ?? 1, bytes: payload)
        case 6: ready = buffer.insert(frame: frame, bytes: payload)
        case 7...14:
            ready = buffer.insertParity(frame: frame, group: draw(4), count: count,
                                        groupSize: action == 7 ? 3 : 4, lastLength: 31, payload: payload, now: now)
        default:
            for _ in 0..<(action == 15 ? 2 : 1) {
                ready += buffer.insert(frame: frame, index: action == 16 ? count : index,
                                       count: action == 17 ? count + 1 : count, payload: payload, now: now)
            }
        }
        let requests = buffer.missing(now: now).map { [$0.frame, UInt64($0.range?.lowerBound ?? 999), UInt64($0.range?.upperBound ?? 999)] }
        print(seed, step, buffer.next ?? 0, buffer.waiting, buffer.waitingForStart, buffer.piecesReceived,
              buffer.duplicates, buffer.piecesRebuilt, buffer.nacksSent, buffer.recovery.bitPattern, requests,
              ready.map { "\($0.frame):\(SHA256.hash(data: $0.bytes))" })
    }
}

func bench(_ count: Int, _ mode: String) {
    let last = count == 217 ? 256_000 - 216 * size : size
    let chunks = (0..<count).map { Data(repeating: UInt8(truncatingIfNeeded: $0), count: $0 == count - 1 ? last : size) }
    let expected = chunks.reduce(into: Data()) { $0.append($1) }
    let order = mode == "late" ? chunks.indices.filter { $0 % 20 != 0 } + chunks.indices.filter { $0 % 20 == 0 } : Array(chunks.indices)
    let parity = stride(from: 0, to: count, by: 8).map { DatagramSendBuffer.xor(chunks[$0..<min(count, $0 + 8)]) }
    var samples = [UInt64]()
    for _ in 0..<101 {
        var buffer = Buffer(first: 1)
        let start = DispatchTime.now().uptimeNanoseconds
        if mode == "reset" {
            for i in 0..<(count / 2) { _ = buffer.insert(frame: 1, index: i, count: count, payload: chunks[i], now: 0) }
            buffer = Buffer()
            _ = buffer.insert(frame: 0, bytes: chunks[0])
        }
        var output = Data()
        if mode == "parity" {
            for (group, packet) in parity.enumerated() {
                if let frame = buffer.insertParity(frame: 1, group: group, count: count, groupSize: 8,
                                                   lastLength: last, payload: packet, now: 0).first { output = frame.bytes }
            }
        }
        for i in order where mode != "parity" || i % 8 != 0 {
            if let frame = buffer.insert(frame: 1, index: i, count: count, payload: chunks[i],
                                         now: mode == "late" && i % 20 == 0 ? 0.2 : 0).first { output = frame.bytes }
        }
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        precondition(output == expected)
    }
    print(count, mode, samples.sorted()[50], "ns")
}
if CommandLine.arguments.contains("bench") {
    for count in [16, 64, 217] { for mode in ["ordered", "late", "parity", "reset"] { bench(count, mode) } }
} else {
    var full = Buffer(first: 1)
    for frame in 1...UInt64(Buffer.maximumWaiting + 1) {
        _ = full.insert(frame: frame, index: 0, count: 2, payload: Data([1]), now: 0)
        print(frame, full.waiting, full.piecesReceived)
    }
    for frame in 1...UInt64(Buffer.maximumWaiting + 1) {
        let ready = full.insertParity(frame: frame, group: 1, count: 2, groupSize: 1,
                                      lastLength: 1, payload: Data([2]), now: 1)
        print(frame, full.waiting, full.piecesRebuilt, ready.map { $0.bytes.base64EncodedString() })
    }
    for seed in 1...16 { trace(seed: UInt64(seed)) }
}

import Foundation

// In-memory transports. A frame carries just its sequence number.
enum Kind { case video }
struct WirePacket { let kind: Kind; let payload: Data }
final class SecureChannel {
    var frames = [UInt64]()
    func send(_ packet: WirePacket) { frames.append(packet.payload.integer(at: 0, as: UInt64.self)) }
    func close(reason: String) { fatalError(reason) }
}
final class VideoDatagramSender {
    struct Counters { var sent = 0, resent = 0, parity = 0 }
    func drainCounters(_ callback: (Counters) -> Void) {}
    func send(frame: UInt64, bytes: Data) {}
    func acknowledge(_ frame: UInt64) {}
    func close() {}
}
struct VideoFrame {
    let sequence: UInt64
    func encoded() throws -> Data {
        var data = Data()
        data.appendInteger(sequence)
        return data
    }
}

let late = try (UInt64(31)...38).map { (frame: $0, bytes: try VideoFrame(sequence: $0).encoded()) }
let queue = DispatchQueue(label: "delayed UDP callbacks")
let expected = Array(UInt64(1)...8)
for iteration in 0..<1000 {
    let session = UUID()
    let previous = SecureChannel(), current = SecureChannel()
    let old = VideoRouter(session: session, tcp: previous)
    let sender = VideoDatagramSender()
    precondition(old.accepts(session))
    if iteration % 2 == 0 { old.activate(sender) }
    let resume = DispatchSemaphore(value: 0)
    queue.async {
        resume.wait()
        if iteration % 2 != 0 { old.activate(sender) } // hello raced disconnect
        old.stopped(sender, reason: nil, unsent: late)
        old.send(VideoFrame(sequence: 39))
    }
    old.end()
    // Even a reused negotiation ID must not reopen the old route.
    let next = VideoRouter(session: iteration % 3 == 0 ? nil : session, tcp: current)
    resume.signal()
    queue.sync {}
    precondition(!old.usingUDP && previous.frames.isEmpty)
    next.stopped(sender, reason: nil, unsent: late)
    for frame in expected { next.send(VideoFrame(sequence: frame)) }
    var receiver = DatagramReceiveBuffer()
    let released = current.frames.flatMap { receiver.insert(frame: $0, bytes: Data([0])).map(\.frame) }
    precondition(current.frames == expected && released == expected)
}

let channel = SecureChannel(), sender = VideoDatagramSender()
let route = VideoRouter(session: UUID(), tcp: channel)
var changes = [Bool]()
route.onPathChange = { active, _ in changes.append(active) }
route.activate(sender)
route.stopped(VideoDatagramSender(), reason: nil, unsent: late)
precondition(route.usingUDP && channel.frames.isEmpty)
route.giveUp()
route.stopped(sender, reason: nil, unsent: Array(late.prefix(7)))
route.stopped(sender, reason: nil, unsent: Array(late.suffix(1)))
precondition(channel.frames == late.map(\.frame) && changes == [true, false])
print("1,000 reconnects released 8/8 each. Same-session fallback delivered 7 + 1.")

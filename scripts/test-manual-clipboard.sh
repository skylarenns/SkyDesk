#!/bin/bash
# Exercise the actual manual action with a fake board and channel, without UIKit.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
cat <<'SWIFT'
import Foundation
enum Message { case clipboard(String) }
class Channel {
    var sent = [String]()
    func send(_ message: Message) {
        if case let .clipboard(text) = message { sent.append(text) }
    }
}
enum UIPasteboard { static let general = Board() }
class Board {
    var changeCount = 0
    var reads = 0
    var load: () -> String? = { "fixture" }
    var string: String? { reads += 1; return load() }
}
class Host {
    var control: Channel? = Channel(), notice = "", token = UUID()
    var info: Int? = 1, inBackground = false
    let pasteboardQueue = DispatchQueue(label: "fake")
    func cancel() { manualPaste = nil }
SWIFT
sed -n '/private final class ManualPaste/,/func getClipboard()/ { /func getClipboard()/!p; }' Sources/Pad/ClientModel.swift
cat <<'SWIFT'
}
let host = Host(), board = UIPasteboard.general
let channel = host.control!
var timer = false
func run(_ index: Int) {
    let reads = board.reads
    let gate = DispatchSemaphore(value: 0)
    host.pasteboardQueue.async { gate.wait() }
    board.load = { "fixture" }
    switch index {
    case 0:
        board.load = { Thread.sleep(forTimeInterval: 0.75); return "fixture" }
    case 1: board.load = { nil }
    case 2: board.load = { "" }
    case 3: board.load = { String(repeating: "é", count: 4097) }
    case 4: board.load = { board.changeCount += 1; return "new" }
    case 5...8: break
    case 9: board.load = { String(repeating: "é", count: 4096) }
    default: print("10 cases passed"); exit(0)
    }
    let start = Date()
    if index == 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
            timer = true
            print("timer ms", -start.timeIntervalSinceNow * 1000)
        }
    }
    host.sendClipboard()
    if index == 0 {
        print("return ms", -start.timeIntervalSinceNow * 1000)
        host.sendClipboard()
    }
    if index == 5 { board.changeCount += 1 }
    if index == 6 { host.cancel() } // background then foreground
    if index == 7 { host.token = UUID() }
    if index == 8 { host.control = nil }
    gate.signal()
    host.pasteboardQueue.async {
        DispatchQueue.main.async {
            precondition(timer)
            if index == 0 {
                print("send observed ms", -start.timeIntervalSinceNow * 1000)
                precondition(channel.sent == ["fixture"] && board.reads == 1)
            }
            if index == 5 || index == 6 { precondition(board.reads == reads) }
            if index == 9 { precondition(channel.sent.last?.utf8.count == 8192) }
            precondition(channel.sent.count == (index == 9 ? 2 : 1))
            host.control = channel
            run(index + 1)
        }
    }
}
DispatchQueue.main.async { run(0) }
dispatchMain()
SWIFT
} > "$tmp/main.swift"
swift "$tmp/main.swift"

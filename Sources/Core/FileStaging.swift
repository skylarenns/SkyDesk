import Foundation

/// One lifetime spans offline intake and its first connection attempt. Never reuse after teardown.
final class FileStaging {
    private let lock = NSLock()
    private var cancelled = false
    private static let worker = DispatchQueue(label: "skydesk.outbox", qos: .userInitiated)

    var active: Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled
    }

    @MainActor private(set) var waiting: [URL] = []

    @MainActor func enqueue(_ files: [URL]) {
        guard active else { Self.discard(files); return }
        waiting += files
    }

    @MainActor func drain() -> [URL] {
        defer { waiting = [] }
        return waiting
    }

    @MainActor func cancel() {
        Self.discard(drain())
        lock.lock(); cancelled = true; lock.unlock()
    }

    static func discard(names: [String], in folder: URL) {
        guard !names.isEmpty else { return }
        worker.async {
            for name in names {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    static func discard(_ urls: [URL]) {
        worker.async {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    func stage(_ urls: [URL], in folder: URL, temporaryDirectories: [URL] = [],
               copy: @escaping (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
               deliver: @escaping @MainActor ([URL], String?) -> Void) {
        Self.worker.async { [self] in
            defer {
                for directory in temporaryDirectories { try? FileManager.default.removeItem(at: directory) }
            }
            var staged: [URL] = []
            var failure: String?
            for url in urls {
                guard active else { break }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let target = try FileNames.uniqueURL(for: url.lastPathComponent, in: folder)
                    try copy(url, target)
                    staged.append(target)
                } catch { failure = "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)" }
            }
            DispatchQueue.main.async { [staged, failure] in
                guard self.active else { Self.discard(staged); return }
                deliver(staged, failure)
            }
        }
    }
}

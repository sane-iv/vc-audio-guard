import Foundation

/// A small thread-safe event log: an in-memory ring buffer for the UI plus an
/// append-only file under ~/Library/Logs/VCAudioGuard. Never logs audio or URLs
/// beyond the host name.
public final class EventLog: @unchecked Sendable {
    public enum Category: String, Sendable, Codable {
        case microphone, automation, browser, recovery, app
    }

    public struct Entry: Sendable, Identifiable, Equatable {
        public let id: UInt64
        public let date: Date
        public let category: Category
        public let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID: UInt64 = 0
    private let capacity: Int
    private let fileURL: URL?
    private let maxFileSize: UInt64 = 1_000_000
    private var observers: [UUID: @Sendable (Entry) -> Void] = [:]

    public static var logsDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/VCAudioGuard", isDirectory: true)
    }

    public init(fileName: String? = "events.log", capacity: Int = 500) {
        self.capacity = capacity
        if let fileName {
            try? FileManager.default.createDirectory(at: Self.logsDirectory, withIntermediateDirectories: true)
            fileURL = Self.logsDirectory.appendingPathComponent(fileName)
        } else {
            fileURL = nil
        }
    }

    public func log(_ category: Category, _ message: String) {
        let entry: Entry = lock.withLock {
            nextID += 1
            let entry = Entry(id: nextID, date: Date(), category: category, message: message)
            entries.append(entry)
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
            return entry
        }
        append(entry)
        let callbacks = lock.withLock { Array(observers.values) }
        callbacks.forEach { $0(entry) }
    }

    public var recent: [Entry] { lock.withLock { entries } }

    @discardableResult
    public func observe(_ callback: @escaping @Sendable (Entry) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = callback }
        return id
    }

    public func clear() { lock.withLock { entries.removeAll() } }

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func append(_ entry: Entry) {
        guard let fileURL else { return }
        let line = "\(Self.formatter.string(from: entry.date)) [\(entry.category.rawValue)] \(entry.message)\n"
        lock.withLock {
            if let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64, size > maxFileSize {
                let rotated = fileURL.appendingPathExtension("1")
                try? FileManager.default.removeItem(at: rotated)
                try? FileManager.default.moveItem(at: fileURL, to: rotated)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: fileURL)
            }
        }
    }
}

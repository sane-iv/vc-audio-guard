import Foundation

/// What VC Audio Guard owes one device: the original values of the controls
/// it changed (or is about to change). Keyed by UID, never by AudioDeviceID,
/// because IDs are reused after disconnects.
public struct MuteRecord: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        /// Saved before the first HAL write; the writes may or may not have happened.
        case applying
        /// Writes finished; `originals` lists exactly the controls changed.
        case muted
    }

    public var uid: String
    public var name: String
    /// `ControlAddress.key` → value before VC Audio Guard touched it.
    public var originals: [String: Double]
    public var phase: Phase
    /// Process that made the record; the watchdog restores only when it is dead.
    public var ownerPID: Int32
    public var updatedAt: Date

    public init(uid: String, name: String, originals: [String: Double], phase: Phase,
                ownerPID: Int32 = ProcessInfo.processInfo.processIdentifier, updatedAt: Date = Date()) {
        self.uid = uid
        self.name = name
        self.originals = originals
        self.phase = phase
        self.ownerPID = ownerPID
        self.updatedAt = updatedAt
    }

    public var controls: [ControlAddress: Double] {
        Dictionary(uniqueKeysWithValues: originals.compactMap { key, value in ControlAddress(key: key).map { ($0, value) } })
    }
}

public enum MuteStateStoreError: Error, CustomStringConvertible {
    case unreadable(path: String, underlying: String)
    case unwritable(path: String, underlying: String)

    public var description: String {
        switch self {
        case .unreadable(let path, let why): "Mute state at \(path) is unreadable: \(why)"
        case .unwritable(let path, let why): "Mute state at \(path) could not be saved: \(why)"
        }
    }
}

/// Persistent store for `MuteRecord`s, shared by the app and the watchdog.
public protocol MuteStateStoring: Sendable {
    func load() throws -> [String: MuteRecord]
    /// Read-modify-write under an exclusive lock. The transform's result is durable when this returns.
    func update(_ transform: (inout [String: MuteRecord]) -> Void) throws
}

/// JSON file store at `~/Library/Application Support/VCAudioGuard/mute-state.json`.
/// Writes are atomic (temp file + rename) and serialised across processes with `flock`.
public struct FileMuteStateStore: MuteStateStoring {
    public let url: URL
    private var lockURL: URL { url.appendingPathExtension("lock") }

    private struct FileFormat: Codable {
        var version = 1
        var records: [String: MuteRecord]
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("VCAudioGuard", isDirectory: true).appendingPathComponent("mute-state.json")
    }

    public init(url: URL = FileMuteStateStore.defaultURL) {
        self.url = url
    }

    public func load() throws -> [String: MuteRecord] {
        try withLock(exclusive: false) { try readUnlocked() }
    }

    public func update(_ transform: (inout [String: MuteRecord]) -> Void) throws {
        try withLock(exclusive: true) {
            var records = try readUnlocked()
            let before = records
            transform(&records)
            guard records != before else { return }
            try writeUnlocked(records)
        }
    }

    private func readUnlocked() throws -> [String: MuteRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(FileFormat.self, from: data).records
        } catch {
            // Never treat a damaged file as "nothing owed": that would strand muted microphones.
            throw MuteStateStoreError.unreadable(path: url.path, underlying: String(describing: error))
        }
    }

    private func writeUnlocked(_ records: [String: MuteRecord]) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(FileFormat(records: records))
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw MuteStateStoreError.unwritable(path: url.path, underlying: String(describing: error))
        }
    }

    private func withLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw MuteStateStoreError.unwritable(path: directory.path, underlying: String(describing: error))
        }
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw MuteStateStoreError.unwritable(path: lockURL.path, underlying: String(cString: strerror(errno)))
        }
        defer { close(fd) }
        while flock(fd, exclusive ? LOCK_EX : LOCK_SH) != 0 {
            guard errno == EINTR else {
                throw MuteStateStoreError.unwritable(path: lockURL.path, underlying: String(cString: strerror(errno)))
            }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// In-memory store for tests and previews.
public final class InMemoryMuteStateStore: MuteStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: MuteRecord]
    public private(set) var writeCount = 0

    public init(_ records: [String: MuteRecord] = [:]) {
        self.records = records
    }

    public func load() throws -> [String: MuteRecord] { lock.withLock { records } }

    public func update(_ transform: (inout [String: MuteRecord]) -> Void) throws {
        lock.withLock {
            transform(&records)
            writeCount += 1
        }
    }
}

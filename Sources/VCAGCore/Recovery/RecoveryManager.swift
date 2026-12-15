import Darwin
import Foundation

/// Fail-open recovery: restores devices whose restore record belongs to a
/// process that is no longer running. Used by the watchdog and, as a second
/// layer, by the app on launch.
public struct RecoveryManager: Sendable {
    public let operations: MuteOperations
    public let log: EventLog
    /// Executable names allowed to own records. A PID reused by anything else counts as dead.
    public static let ownerNames: Set<String> = ["VCAudioGuard", "vcagctl"]

    public init(operations: MuteOperations, log: EventLog) {
        self.operations = operations
        self.log = log
    }

    public struct Pass: Sendable {
        /// UIDs restored (fully) in this pass.
        public var restored: [String] = []
        /// UIDs still owed because the device is absent or a control would not restore.
        public var pending: [String] = []
        /// Owners still alive; their records were left alone.
        public var liveOwners: Set<Int32> = []
        public var error: String?
    }

    /// Restores every record whose owner is dead. `isAlive` is injectable for tests.
    public func restoreOrphans(isAlive: (Int32) -> Bool = RecoveryManager.isOwnerAlive) -> Pass {
        var pass = Pass()
        let records: [String: MuteRecord]
        do { records = try operations.store.load() } catch {
            pass.error = String(describing: error)
            log.log(.recovery, "Cannot read mute state: \(error)")
            return pass
        }
        guard !records.isEmpty else { return pass }
        let inventory = operations.discovery.inventory()
        for (uid, record) in records.sorted(by: { $0.key < $1.key }) {
            if isAlive(record.ownerPID) {
                pass.liveOwners.insert(record.ownerPID)
                continue
            }
            let result = operations.restore(uid: uid, device: inventory?.device(uid: uid))
            switch result.outcome {
            case .restored:
                pass.restored.append(uid)
                let kept = result.keptExternal.isEmpty ? "" : "; kept later changes to \(result.keptExternal.map(\.description).joined(separator: ", "))"
                log.log(.recovery, "Restored \(record.name) after owner pid \(record.ownerPID) exited (\(record.phase.rawValue))\(kept)")
            case .nothingToRestore:
                break
            case .pendingReconnect:
                pass.pending.append(uid)
                log.log(.recovery, "\(record.name) is disconnected; will restore when it reconnects")
            case .partial(let outstanding):
                pass.pending.append(uid)
                log.log(.recovery, "\(record.name): could not restore \(outstanding.joined(separator: ", ")); will retry")
            case .failed(let why):
                pass.pending.append(uid)
                log.log(.recovery, "\(record.name): restore failed: \(why)")
            }
        }
        return pass
    }

    /// True if `pid` is running and is a VC Audio Guard process.
    public static func isOwnerAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) != 0 && errno != EPERM { return false }
        guard let path = executablePath(of: pid) else { return false }
        return ownerNames.contains(URL(fileURLWithPath: path).lastPathComponent)
    }

    /// The executable path of a running process.
    public static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}

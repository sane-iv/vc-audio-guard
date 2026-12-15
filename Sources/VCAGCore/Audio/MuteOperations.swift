import CoreAudio
import Foundation

/// Synchronous mute/restore of single devices. No threading and no
/// listeners: `MicrophoneManager` and the recovery watchdog both drive this.
///
/// Invariants:
/// - A record is persisted *before* the first HAL write (write-ahead).
/// - Only controls VC Audio Guard changed are ever restored.
/// - A control is restored only if it still holds VC Audio Guard's mute
///   target; anything else is a later change by someone else and is kept.
/// - A device that was already silent and is not owned is never touched.
public struct MuteOperations: Sendable {
    public let hardware: any AudioHardware
    public let store: any MuteStateStoring
    public let discovery: DeviceDiscovery
    /// Gains above zero but below this are driver rebounds that need another write.
    public static let residualGain = 0.01

    public init(hardware: any AudioHardware, store: any MuteStateStoring) {
        self.hardware = hardware
        self.store = store
        self.discovery = DeviceDiscovery(hardware: hardware)
    }

    public struct MuteResult: Sendable {
        public let outcome: DeviceMuteOutcome
        public let device: AudioDevice
        /// Controls written in this call, with the setter status.
        public let writes: [(address: ControlAddress, status: OSStatus)]
    }

    public struct RestoreResult: Sendable {
        public let outcome: DeviceRestoreOutcome
        /// Controls whose later external value was kept instead of the snapshot.
        public let keptExternal: [ControlAddress]
        public let device: AudioDevice?
        /// Controls written back in this call, with the value restored.
        public var restored: [ControlAddress: Double] = [:]
    }

    // MARK: Mute

    /// Mutes one device. `kinds` limits which controls are written; the app
    /// always uses all of them, diagnostics use subsets to compare strategies.
    public func mute(_ snapshot: AudioDevice, policy: MutePolicy = .switchAndLevel,
                     kinds explicitKinds: Set<ControlKind>? = nil) -> MuteResult {
        // Always decide from a fresh read, never from a stale snapshot.
        let device = discovery.describe(snapshot.id, uid: snapshot.uid, isDefault: snapshot.isDefaultInput)
        guard hardware.isAlive(device.id) else { return MuteResult(outcome: .unavailable, device: device, writes: []) }

        let records: [String: MuteRecord]
        do { records = try store.load() } catch {
            return MuteResult(outcome: .failed(String(describing: error)), device: device, writes: [])
        }
        let owned = records[device.uid] != nil

        // A device the user already fully closed is left alone. When only part of it
        // is closed, only the open controls are written and recorded, so the
        // user's own settings are never "restored" open.
        if !owned && device.silence(policy: policy) == .closed {
            return MuteResult(outcome: .alreadyMuted, device: device, writes: [])
        }

        // Mute switches first (instant silence), then gains.
        let kinds = explicitKinds ?? policy.kinds(for: device)
        let plan = device.openWritableControls
            .filter { kinds.contains($0.address.kind) }
            .sorted { lhs, rhs in
                (lhs.address.kind == .muteSwitch ? 0 : 1, lhs.address) < (rhs.address.kind == .muteSwitch ? 0 : 1, rhs.address)
            }

        if plan.isEmpty {
            return MuteResult(outcome: evaluate(device, policy: policy, failures: []), device: device, writes: [])
        }

        // Write-ahead: the originals are durable before the HAL is touched.
        do {
            try store.update { records in
                var record = records[device.uid]
                    ?? MuteRecord(uid: device.uid, name: device.name, originals: [:], phase: .applying)
                for control in plan where record.originals[control.address.key] == nil {
                    record.originals[control.address.key] = control.value
                }
                record.phase = .applying
                record.ownerPID = ProcessInfo.processInfo.processIdentifier
                record.updatedAt = Date()
                records[device.uid] = record
            }
        } catch {
            return MuteResult(outcome: .failed("Not muting: \(error)"), device: device, writes: [])
        }

        var writes: [(ControlAddress, OSStatus)] = []
        for control in plan {
            let address = control.address
            var status = hardware.write(address.kind.muteTarget, to: address, on: device.id)
            // Some drivers rebound to a tiny gain after a zero write. Correct it once.
            if status == noErr, address.kind.isGain, let back = hardware.read(address, on: device.id),
               back > 0, back < Self.residualGain {
                status = hardware.write(0, to: address, on: device.id)
            }
            writes.append((address, status))
        }

        let after = discovery.describe(device.id, uid: device.uid, isDefault: device.isDefaultInput)

        // Forget originals only where the setter failed *and* nothing changed, so
        // a driver that applies a write late is still restored.
        let failedUnchanged = Set(writes.compactMap { address, status -> String? in
            guard status != noErr, let original = plan.first(where: { $0.address == address })?.value,
                  let now = after.control(address)?.value, Self.matches(now, original, kind: address.kind)
            else { return nil }
            return address.key
        })
        do {
            try store.update { records in
                guard var record = records[device.uid] else { return }
                for key in failedUnchanged { record.originals.removeValue(forKey: key) }
                record.phase = .muted
                record.updatedAt = Date()
                records[device.uid] = record.originals.isEmpty ? nil : record
            }
        } catch {
            // The applying-phase record is still on disk; recovery treats it conservatively.
            return MuteResult(outcome: .failed("Muted, but state could not be saved: \(error)"), device: after, writes: writes)
        }

        let failures = writes.filter { $0.1 != noErr }.map(\.0)
        return MuteResult(outcome: evaluate(after, policy: policy, failures: failures), device: after, writes: writes)
    }

    private func evaluate(_ device: AudioDevice, policy: MutePolicy, failures: [ControlAddress]) -> DeviceMuteOutcome {
        let refused = failures.isEmpty ? "" : " (refused: \(failures.map(\.description).joined(separator: ", ")))"
        switch device.silence(policy: policy) {
        case .closed:
            return .muted
        case .switchOnly:
            return .notSilenced("The mute switch is engaged but the input level is still open" + refused)
        case .levelOnly:
            if device.hasWritableSwitch {
                return .notSilenced("The input level is 0 but the mute switch did not engage" + refused)
            }
            return .levelOnly
        case .open:
            if device.capability == .unsupported { return .unsupported }
            if !failures.isEmpty { return .failed("The device refused the mute" + refused) }
            return .notSilenced("The device accepted the mute but still reports an open input")
        }
    }

    // MARK: Restore

    /// Restores one owned device. `device` is the live device for `uid`, or nil if absent.
    public func restore(uid: String, device: AudioDevice?) -> RestoreResult {
        let record: MuteRecord?
        do { record = try store.load()[uid] } catch {
            return RestoreResult(outcome: .failed(String(describing: error)), keptExternal: [], device: device)
        }
        guard let record else { return RestoreResult(outcome: .nothingToRestore, keptExternal: [], device: device) }
        guard let device, hardware.isAlive(device.id), hardware.uid(of: device.id) == uid else {
            return RestoreResult(outcome: .pendingReconnect, keptExternal: [], device: device)
        }

        var outstanding: [String: Double] = [:]
        var keptExternal: [ControlAddress] = []
        var restored: [ControlAddress: Double] = [:]
        // Gains first, mute switch last.
        for (address, original) in record.controls.sorted(by: { $0.key < $1.key }) {
            guard hardware.hasControl(address, on: device.id) else {
                // The control disappeared (e.g. a different layout after reconnect). Nothing to restore.
                continue
            }
            guard let current = hardware.read(address, on: device.id) else {
                outstanding[address.key] = original
                continue
            }
            if Self.matches(current, original, kind: address.kind) { continue }
            guard Self.matches(current, address.kind.muteTarget, kind: address.kind) else {
                // Someone else changed it after VC Audio Guard: respect their value.
                keptExternal.append(address)
                continue
            }
            let status = hardware.write(original, to: address, on: device.id)
            let back = hardware.read(address, on: device.id)
            if status != noErr || !(back.map { Self.matches($0, original, kind: address.kind) } ?? false) {
                outstanding[address.key] = original
            } else {
                restored[address] = original
            }
        }

        do {
            try store.update { records in
                guard var current = records[uid] else { return }
                current.originals = outstanding
                current.updatedAt = Date()
                records[uid] = outstanding.isEmpty ? nil : current
            }
        } catch {
            return RestoreResult(outcome: .failed("Restored, but state could not be saved: \(error)"),
                                 keptExternal: keptExternal, device: device)
        }

        let after = discovery.describe(device.id, uid: uid, isDefault: device.isDefaultInput)
        let outcome: DeviceRestoreOutcome = outstanding.isEmpty
            ? .restored : .partial(outstanding: outstanding.keys.sorted())
        return RestoreResult(outcome: outcome, keptExternal: keptExternal, device: after, restored: restored)
    }

    /// Clears controls that silence a device although VC Audio Guard holds no record for
    /// them. Only for an explicit user request to unmute: the switch is opened; a gain at 0
    /// is left alone because its intended level is unknown. Returns the controls opened.
    public func openUnowned(_ snapshot: AudioDevice) -> [ControlAddress] {
        guard (try? store.load()[snapshot.uid]) == nil else { return [] }
        let device = discovery.describe(snapshot.id, uid: snapshot.uid, isDefault: snapshot.isDefaultInput)
        var opened: [ControlAddress] = []
        for control in device.controls where control.address.kind == .muteSwitch && control.writable == true {
            guard let value = control.value, value >= 0.5 else { continue }
            if hardware.write(0, to: control.address, on: device.id) == noErr,
               let back = hardware.read(control.address, on: device.id), back < 0.5 {
                opened.append(control.address)
            }
        }
        return opened
    }

    /// Value comparison tolerant of driver quantisation for gains; exact for switches.
    public static func matches(_ value: Double, _ target: Double, kind: ControlKind) -> Bool {
        if kind == .muteSwitch { return (value >= 0.5) == (target >= 0.5) }
        if value == 0 || target == 0 { return value == target }
        return abs(value - target) <= 0.002
    }
}

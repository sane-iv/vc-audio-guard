import Foundation

/// The microphone state the UI shows. `.muted` is only produced when every
/// selected device has verified zero input gain.
public enum MicrophoneState: Sendable, Equatable {
    case active
    case muted
    case partiallyMuted(String)
    /// The selected device exposes no control VC Audio Guard can change.
    case unsupported(String)
    case unavailable
    case error(String)

    public var isConfirmedMuted: Bool { self == .muted }
}

/// Evidence that a device's capture is silenced, judged from its controls.
///
/// Measured on a MacBook Pro built-in microphone (see TECHNICAL_DESIGN.md §7):
/// the mute switch alone produced digital silence, while input level 0 alone
/// still captured the room at about −48 dBFS. A zero level is therefore never
/// accepted as proof on its own.
public enum SilenceEvidence: Sendable, Equatable {
    /// Every writable control is closed and a mute switch is engaged.
    case closed
    /// The mute switch is engaged but a writable input level is still open.
    case switchOnly
    /// The input level is zero but no mute switch is engaged (none exists, or it refused).
    /// Some microphones still capture at level zero.
    case levelOnly
    case open
}

/// How a device is muted.
public enum MutePolicy: String, Codable, Sendable, CaseIterable {
    /// Engage the mute switch and set every input level to 0 (default; most robust).
    case switchAndLevel
    /// Engage only the mute switch and leave input levels untouched. Devices with
    /// no switch still get their level set to 0.
    case switchOnly

    public func kinds(for device: AudioDevice) -> Set<ControlKind> {
        switch self {
        case .switchAndLevel: Set(ControlKind.allCases)
        case .switchOnly: device.hasWritableSwitch ? [.muteSwitch] : Set(ControlKind.allCases)
        }
    }
}

public extension AudioDevice {
    var silence: SilenceEvidence { silence(policy: .switchAndLevel) }

    func silence(policy: MutePolicy) -> SilenceEvidence {
        let switchClosed = switchEngaged
        let gainOpen = controls.contains { $0.address.kind.isGain && $0.writable == true && !$0.isClosed }
        if switchClosed { return gainOpen && policy == .switchAndLevel ? .switchOnly : .closed }
        return gainsClosed ? .levelOnly : .open
    }

    /// Controls a mute under `policy` would still have to write.
    func pendingControls(policy: MutePolicy) -> [ControlSnapshot] {
        let kinds = policy.kinds(for: self)
        return openWritableControls.filter { kinds.contains($0.address.kind) }
    }

    /// Main switch engaged, or every channel's switch engaged.
    var switchEngaged: Bool {
        if control(ControlAddress(.muteSwitch))?.value == 1 { return true }
        guard inputChannelCount > 0,
              control(ControlAddress(.muteSwitch, element: 1)) != nil else { return false }
        return (1...UInt32(inputChannelCount)).allSatisfy { control(ControlAddress(.muteSwitch, element: $0))?.value == 1 }
    }

    /// No writable level is open, and a main level or every channel level reads zero.
    var gainsClosed: Bool {
        let gains = controls.filter { $0.address.kind.isGain }
        guard !gains.isEmpty else { return false }
        if gains.contains(where: { $0.writable == true && !$0.isClosed }) { return false }
        let mains = gains.filter { $0.address.element == 0 && $0.value != nil }
        if !mains.isEmpty && mains.allSatisfy({ $0.value == 0 }) { return true }
        return inputChannelCount > 0 && (1...UInt32(inputChannelCount)).allSatisfy { channel in
            control(ControlAddress(.volumeScalar, element: channel))?.value == 0
        }
    }

    var hasWritableGain: Bool { controls.contains { $0.address.kind.isGain && $0.writable == true } }
    var hasWritableSwitch: Bool { controls.contains { $0.address.kind == .muteSwitch && $0.writable == true } }

    /// Writable, readable controls not yet at their mute target: what a mute would write.
    var openWritableControls: [ControlSnapshot] {
        controls.filter { $0.writable == true && $0.value != nil && !$0.isClosed }
    }
}

/// The outcome of muting one device.
public enum DeviceMuteOutcome: Sendable, Equatable {
    /// Verified: every writable control is closed, including a mute switch.
    case muted
    /// Already fully closed before VC Audio Guard acted; left untouched and never restored.
    case alreadyMuted
    /// The device has no mute switch; only its input level could be set to zero,
    /// which does not silence every microphone.
    case levelOnly
    /// Writes were accepted (or partly accepted) but the device still reports an open control.
    case notSilenced(String)
    case unsupported
    case unavailable
    case failed(String)

    public var isVerifiedSilent: Bool { self == .muted || self == .alreadyMuted }
}

/// The outcome of restoring one device.
public enum DeviceRestoreOutcome: Sendable, Equatable {
    /// Every changed control is back to its original value.
    case restored
    /// VC Audio Guard had not changed this device.
    case nothingToRestore
    /// The device is disconnected; it will be restored when it returns.
    case pendingReconnect
    /// Some controls could not be restored and remain recorded for retry.
    case partial(outstanding: [String])
    case failed(String)
}

/// The status of one device as reported to the app.
public struct DeviceStatus: Sendable, Equatable, Identifiable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let transport: TransportType
    public let isDefaultInput: Bool
    public let isTargeted: Bool
    public let capability: MuteCapability
    public let silence: SilenceEvidence
    /// VC Audio Guard holds a restore record for it.
    public let isOwned: Bool
    public let lastMute: DeviceMuteOutcome?
    public let lastRestore: DeviceRestoreOutcome?

    public init(uid: String, name: String, transport: TransportType, isDefaultInput: Bool, isTargeted: Bool,
                capability: MuteCapability, silence: SilenceEvidence, isOwned: Bool,
                lastMute: DeviceMuteOutcome?, lastRestore: DeviceRestoreOutcome?) {
        self.uid = uid; self.name = name; self.transport = transport; self.isDefaultInput = isDefaultInput
        self.isTargeted = isTargeted; self.capability = capability; self.silence = silence; self.isOwned = isOwned
        self.lastMute = lastMute; self.lastRestore = lastRestore
    }
}

/// Which microphones VC Audio Guard mutes.
public enum MicrophoneSelection: Codable, Sendable, Equatable, Hashable {
    /// The system default input (the default setting).
    case defaultInput
    /// Every input device with writable controls.
    case allDevices
    /// Specific devices by UID.
    case specific([String])
}

/// Who asked for a mute-state change. External changes never alter the desired state.
public enum ChangeOrigin: String, Sendable, Codable {
    case manual, automatic, recovery
}

public struct MicrophoneStatus: Sendable, Equatable {
    public var state: MicrophoneState
    public var wantsMute: Bool
    public var selection: MicrophoneSelection
    public var devices: [DeviceStatus]
    public var defaultInputName: String?
    /// UIDs still owed a restore while disconnected.
    public var pendingReconnectUIDs: [String]
    public var warnings: [String]
    /// One-off informational events from this update (e.g. a repaired stale mute).
    public var notices: [String] = []
    public var updatedAt: Date

    public init(state: MicrophoneState, wantsMute: Bool, selection: MicrophoneSelection, devices: [DeviceStatus],
                defaultInputName: String?, pendingReconnectUIDs: [String], warnings: [String], updatedAt: Date) {
        self.state = state; self.wantsMute = wantsMute; self.selection = selection; self.devices = devices
        self.defaultInputName = defaultInputName; self.pendingReconnectUIDs = pendingReconnectUIDs
        self.warnings = warnings; self.updatedAt = updatedAt
    }

    public static let initial = MicrophoneStatus(state: .unavailable, wantsMute: false, selection: .defaultInput,
                                                 devices: [], defaultInputName: nil, pendingReconnectUIDs: [],
                                                 warnings: [], updatedAt: .distantPast)
}

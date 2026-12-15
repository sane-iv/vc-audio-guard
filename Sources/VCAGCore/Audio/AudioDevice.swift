import CoreAudio
import AudioToolbox

/// The three input controls VC Audio Guard may read and write.
public enum ControlKind: String, Codable, Sendable, CaseIterable, Comparable {
    /// `kAudioHardwareServiceDeviceProperty_VirtualMainVolume` (element 0 only).
    case virtualMainVolume
    /// `kAudioDevicePropertyVolumeScalar`, 0...1.
    case volumeScalar
    /// `kAudioDevicePropertyMute`, 0 or 1.
    case muteSwitch

    public var selector: AudioObjectPropertySelector {
        switch self {
        case .virtualMainVolume: kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        case .volumeScalar: kAudioDevicePropertyVolumeScalar
        case .muteSwitch: kAudioDevicePropertyMute
        }
    }

    public var isGain: Bool { self != .muteSwitch }

    /// The value that means "closed" for this control.
    public var muteTarget: Double { self == .muteSwitch ? 1 : 0 }

    /// Restore order: gains first, the mute switch last, so a device never
    /// opens at a level other than the one it is being restored to.
    private var restoreRank: Int {
        switch self {
        case .virtualMainVolume: 0
        case .volumeScalar: 1
        case .muteSwitch: 2
        }
    }

    public static func < (lhs: ControlKind, rhs: ControlKind) -> Bool { lhs.restoreRank < rhs.restoreRank }
}

/// One input-scope control on one element (0 = main, 1...N = channels).
public struct ControlAddress: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let kind: ControlKind
    public let element: UInt32

    public init(_ kind: ControlKind, element: UInt32 = 0) {
        self.kind = kind
        self.element = element
    }

    /// Stable string key used for persistence.
    public var key: String { "\(kind.rawValue):\(element)" }

    public init?(key: String) {
        let parts = key.split(separator: ":")
        guard parts.count == 2, let kind = ControlKind(rawValue: String(parts[0])),
              let element = UInt32(parts[1]) else { return nil }
        self.init(kind, element: element)
    }

    public var propertyAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kind.selector, mScope: kAudioDevicePropertyScopeInput, mElement: element)
    }

    public var description: String { element == 0 ? "\(kind.rawValue)[main]" : "\(kind.rawValue)[ch\(element)]" }

    public static func < (lhs: ControlAddress, rhs: ControlAddress) -> Bool {
        lhs.kind == rhs.kind ? lhs.element < rhs.element : lhs.kind < rhs.kind
    }

    /// Every address worth probing on a device with `channelCount` input channels.
    /// Never fewer than a stereo pair: some drivers hide their real layout.
    public static func candidates(channelCount: Int) -> [ControlAddress] {
        let channels = UInt32(max(channelCount, 2))
        let elements = [UInt32(0)] + Array(1...channels)
        return [ControlAddress(.virtualMainVolume)]
            + elements.map { ControlAddress(.volumeScalar, element: $0) }
            + elements.map { ControlAddress(.muteSwitch, element: $0) }
    }
}

/// A control as observed at one moment.
public struct ControlSnapshot: Hashable, Sendable {
    public let address: ControlAddress
    /// `nil` when the property exists but could not be read.
    public let value: Double?
    /// `nil` when the HAL could not say whether it is settable.
    public let writable: Bool?

    public init(address: ControlAddress, value: Double?, writable: Bool?) {
        self.address = address
        self.value = value
        self.writable = writable
    }

    public var isClosed: Bool { value.map { ControlSnapshot.isClosed($0, kind: address.kind) } ?? false }

    static func isClosed(_ value: Double, kind: ControlKind) -> Bool {
        kind == .muteSwitch ? value >= 0.5 : value == 0
    }
}

public enum TransportType: String, Sendable, Codable {
    case builtIn, usb, bluetooth, bluetoothLE, aggregate, virtual, thunderbolt, hdmi, displayPort, airPlay, pci, firewire, unknown

    public init(coreAudio value: UInt32) {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .aggregate
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypePCI: self = .pci
        case kAudioDeviceTransportTypeFireWire: self = .firewire
        default: self = .unknown
        }
    }
}

/// What VC Audio Guard can do with a device, decided from its controls.
public enum MuteCapability: String, Sendable, Codable {
    /// Writable gain and writable mute switch.
    case fullControl
    /// Writable gain only. Level zero does not silence every microphone, so this is a warning.
    case gainOnly
    /// Writable mute switch only.
    case switchOnly
    /// Nothing writable.
    case unsupported

    public var canVerifySilence: Bool { self == .fullControl || self == .switchOnly }
}

/// An input device as discovered at one moment.
public struct AudioDevice: Hashable, Sendable, Identifiable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let transport: TransportType
    public let inputChannelCount: Int
    public let isDefaultInput: Bool
    public let isRunningSomewhere: Bool
    public let controls: [ControlSnapshot]

    public init(id: AudioDeviceID, uid: String, name: String, transport: TransportType, inputChannelCount: Int,
                isDefaultInput: Bool, isRunningSomewhere: Bool, controls: [ControlSnapshot]) {
        self.id = id
        self.uid = uid
        self.name = name
        self.transport = transport
        self.inputChannelCount = inputChannelCount
        self.isDefaultInput = isDefaultInput
        self.isRunningSomewhere = isRunningSomewhere
        self.controls = controls.sorted { $0.address < $1.address }
    }

    public var capability: MuteCapability {
        let gain = controls.contains { $0.address.kind.isGain && $0.writable == true }
        let mute = controls.contains { $0.address.kind == .muteSwitch && $0.writable == true }
        switch (gain, mute) {
        case (true, true): return .fullControl
        case (true, false): return .gainOnly
        case (false, true): return .switchOnly
        case (false, false): return .unsupported
        }
    }

    public func control(_ address: ControlAddress) -> ControlSnapshot? {
        controls.first { $0.address == address }
    }
}

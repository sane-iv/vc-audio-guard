import CoreAudio
import Foundation

/// The narrow slice of the Core Audio HAL that VC Audio Guard uses.
/// `CoreAudioController` is the real implementation; tests substitute a fake.
///
/// Calls can block while the audio daemon reconfigures a device, so callers
/// must never invoke them on the main thread.
public protocol AudioHardware: Sendable {
    /// All device IDs, or `nil` if the HAL could not be queried.
    func deviceIDs() -> [AudioDeviceID]?
    func defaultInputDevice() -> AudioDeviceID?
    func uid(of device: AudioDeviceID) -> String?
    func name(of device: AudioDeviceID) -> String?
    func transport(of device: AudioDeviceID) -> TransportType
    /// Total input channels from the stream configuration. `nil` if unreadable, 0 for output-only devices.
    func inputChannelCount(of device: AudioDeviceID) -> Int?
    func isAlive(_ device: AudioDeviceID) -> Bool
    func isRunningSomewhere(_ device: AudioDeviceID) -> Bool

    func hasControl(_ address: ControlAddress, on device: AudioDeviceID) -> Bool
    /// `nil` when the HAL returned an error for the settable query.
    func isSettable(_ address: ControlAddress, on device: AudioDeviceID) -> Bool?
    /// The value, normalised to `Double`: 0/1 for mute switches, 0...1 for gains.
    func read(_ address: ControlAddress, on device: AudioDeviceID) -> Double?
    /// Returns the `OSStatus` of the setter. `noErr` does not prove the driver applied it.
    func write(_ value: Double, to address: ControlAddress, on device: AudioDeviceID) -> OSStatus

    /// Registers a property listener. The handler runs on `queue`.
    func addListener(_ property: ObservedProperty, on object: AudioObjectID, queue: DispatchQueue,
                     handler: @escaping @Sendable () -> Void) -> ListenerToken?
    func removeListener(_ token: ListenerToken)

    /// Every Core Audio process object with its PID and whether it is capturing input
    /// (macOS 14+). Metadata only; never touches audio. `nil` if unavailable.
    func processInputStates() -> [ProcessInputState]?
}

/// Whether one process is currently running audio input.
public struct ProcessInputState: Sendable, Hashable {
    public let object: AudioObjectID
    public let pid: pid_t
    public let runningInput: Bool

    public init(object: AudioObjectID, pid: pid_t, runningInput: Bool) {
        self.object = object; self.pid = pid; self.runningInput = runningInput
    }
}

/// Properties VC Audio Guard listens to.
public enum ObservedProperty: Hashable, Sendable {
    /// On the system object: the device list.
    case deviceList
    /// On the system object: the default input device.
    case defaultInput
    /// On a device: whether it is alive.
    case deviceAlive
    /// On a device: one input control.
    case control(ControlAddress)
    /// On the system object: the list of audio process objects.
    case processList
    /// On a process object: whether it is running input.
    case processRunningInput

    public var propertyAddress: AudioObjectPropertyAddress {
        switch self {
        case .deviceList:
            AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        case .defaultInput:
            AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        case .deviceAlive:
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        case .control(let address):
            address.propertyAddress
        case .processList:
            AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        case .processRunningInput:
            AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
    }
}

/// Opaque handle for a registered listener.
public final class ListenerToken: @unchecked Sendable {
    public let object: AudioObjectID
    public let property: ObservedProperty
    let queue: DispatchQueue
    let block: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, property: ObservedProperty, queue: DispatchQueue,
         block: @escaping AudioObjectPropertyListenerBlock) {
        self.object = object
        self.property = property
        self.queue = queue
        self.block = block
    }
}

/// Process-level capture information (macOS 14+), used for diagnostics only.
public struct CapturingProcess: Sendable, Hashable {
    public let pid: pid_t
    public let bundleID: String?
}

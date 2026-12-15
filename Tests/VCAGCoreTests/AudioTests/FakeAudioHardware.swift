import CoreAudio
import Foundation
@testable import VCAGCore

/// A scriptable HAL for tests. Simulates drivers that ignore writes, refuse
/// them, rebound to a small gain, couple controls, or disconnect.
final class FakeAudioHardware: AudioHardware, @unchecked Sendable {
    struct Control {
        var value: Double?
        var writable: Bool? = true
        /// Accept the write (noErr) but keep the old value.
        var ignoresWrites = false
        /// Return an error from the setter.
        var refuses = false
        /// After a zero write, report this small value once.
        var reboundTo: Double?
    }

    struct Device {
        var uid: String
        var name: String
        var channels: Int?
        var transport: TransportType = .usb
        var alive = true
        var running = false
        var controls: [ControlAddress: Control]
        /// Writing the key also sets these addresses (e.g. virtual main ↔ scalar[0]).
        var couplings: [ControlAddress: [ControlAddress]] = [:]
    }

    private let lock = NSLock()
    private var devices: [AudioDeviceID: Device] = [:]
    private var order: [AudioDeviceID] = []
    var defaultInput: AudioDeviceID?
    /// Simulated Core Audio process objects: object ID → (pid, running input).
    var processes: [AudioObjectID: (pid: pid_t, running: Bool)] = [:]
    var deviceListReadable = true
    private(set) var writeLog: [(AudioDeviceID, ControlAddress, Double)] = []
    private var listeners: [ObjectIdentifier: (AudioObjectID, ObservedProperty, @Sendable () -> Void)] = [:]

    func add(_ id: AudioDeviceID, _ device: Device, isDefault: Bool = false) {
        lock.withLock {
            devices[id] = device
            if !order.contains(id) { order.append(id) }
            if isDefault { defaultInput = id }
        }
    }

    func remove(_ id: AudioDeviceID) {
        lock.withLock {
            devices[id] = nil
            order.removeAll { $0 == id }
            if defaultInput == id { defaultInput = nil }
        }
    }

    func value(_ id: AudioDeviceID, _ address: ControlAddress) -> Double? {
        lock.withLock { devices[id]?.controls[address]?.value }
    }

    /// Simulates another app or the user changing a control.
    func externalSet(_ id: AudioDeviceID, _ address: ControlAddress, _ value: Double) {
        lock.withLock { devices[id]?.controls[address]?.value = value }
    }

    func mutate(_ id: AudioDeviceID, _ body: (inout Device) -> Void) {
        lock.withLock { if devices[id] != nil { body(&devices[id]!) } }
    }

    var writes: [(AudioDeviceID, ControlAddress, Double)] { lock.withLock { writeLog } }
    func clearWriteLog() { lock.withLock { writeLog.removeAll() } }

    // MARK: AudioHardware

    func processInputStates() -> [ProcessInputState]? {
        lock.withLock { processes.map { ProcessInputState(object: $0.key, pid: $0.value.pid, runningInput: $0.value.running) } }
    }

    func setProcess(_ object: AudioObjectID, pid: pid_t, running: Bool) {
        lock.withLock { processes[object] = (pid, running) }
    }

    func deviceIDs() -> [AudioDeviceID]? { lock.withLock { deviceListReadable ? order : nil } }
    func defaultInputDevice() -> AudioDeviceID? { lock.withLock { defaultInput } }
    func uid(of device: AudioDeviceID) -> String? { lock.withLock { devices[device]?.uid } }
    func name(of device: AudioDeviceID) -> String? { lock.withLock { devices[device]?.name } }
    func transport(of device: AudioDeviceID) -> TransportType { lock.withLock { devices[device]?.transport ?? .unknown } }
    func inputChannelCount(of device: AudioDeviceID) -> Int? { lock.withLock { devices[device]?.channels } }
    func isAlive(_ device: AudioDeviceID) -> Bool { lock.withLock { devices[device]?.alive ?? false } }
    func isRunningSomewhere(_ device: AudioDeviceID) -> Bool { lock.withLock { devices[device]?.running ?? false } }

    func hasControl(_ address: ControlAddress, on device: AudioDeviceID) -> Bool {
        lock.withLock { devices[device]?.controls[address] != nil }
    }

    func isSettable(_ address: ControlAddress, on device: AudioDeviceID) -> Bool? {
        lock.withLock { devices[device]?.controls[address]?.writable }
    }

    func read(_ address: ControlAddress, on device: AudioDeviceID) -> Double? {
        lock.withLock { devices[device]?.controls[address]?.value }
    }

    func write(_ value: Double, to address: ControlAddress, on device: AudioDeviceID) -> OSStatus {
        lock.withLock {
            guard var dev = devices[device], var control = dev.controls[address] else {
                return OSStatus(kAudioHardwareBadDeviceError)
            }
            writeLog.append((device, address, value))
            guard control.writable == true, !control.refuses else { return OSStatus(kAudioHardwareIllegalOperationError) }
            if !control.ignoresWrites {
                if value == 0, let rebound = control.reboundTo {
                    control.value = rebound
                    control.reboundTo = nil
                } else {
                    control.value = value
                }
                for coupled in dev.couplings[address] ?? [] { dev.controls[coupled]?.value = control.value }
            }
            dev.controls[address] = control
            devices[device] = dev
            return noErr
        }
    }

    func addListener(_ property: ObservedProperty, on object: AudioObjectID, queue: DispatchQueue,
                     handler: @escaping @Sendable () -> Void) -> ListenerToken? {
        let token = ListenerToken(object: object, property: property, queue: queue, block: { _, _ in })
        lock.withLock { listeners[ObjectIdentifier(token)] = (object, property, handler) }
        return token
    }

    func removeListener(_ token: ListenerToken) {
        _ = lock.withLock { listeners.removeValue(forKey: ObjectIdentifier(token)) }
    }

    var listenerCount: Int { lock.withLock { listeners.count } }

    /// Fires every listener registered for `property` on `object`.
    func fire(_ property: ObservedProperty, on object: AudioObjectID) {
        let handlers = lock.withLock { listeners.values.filter { $0.0 == object && $0.1 == property }.map(\.2) }
        handlers.forEach { $0() }
    }
}

extension FakeAudioHardware.Device {
    /// Like the MacBook built-in mic observed in development: 1 channel, master
    /// switch, master scalar coupled to the virtual main volume.
    static func builtIn(volume: Double = 0.5, muted: Double = 0) -> Self {
        Self(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", channels: 1, transport: .builtIn,
             controls: [
                ControlAddress(.virtualMainVolume): .init(value: volume),
                ControlAddress(.volumeScalar): .init(value: volume),
                ControlAddress(.muteSwitch): .init(value: muted),
             ],
             couplings: [
                ControlAddress(.virtualMainVolume): [ControlAddress(.volumeScalar)],
                ControlAddress(.volumeScalar): [ControlAddress(.virtualMainVolume)],
             ])
    }

    /// A stereo USB interface with per-channel gains and no master gain.
    static func usbStereo(uid: String = "USB-1", left: Double = 0.8, right: Double = 0.6) -> Self {
        Self(uid: uid, name: "USB Interface", channels: 2, controls: [
            ControlAddress(.volumeScalar, element: 1): .init(value: left),
            ControlAddress(.volumeScalar, element: 2): .init(value: right),
            ControlAddress(.muteSwitch): .init(value: 0),
        ])
    }

    /// A Bluetooth headset exposing nothing writable.
    static func bluetoothNoControls(uid: String = "BT-1") -> Self {
        Self(uid: uid, name: "Headset", channels: 1, transport: .bluetooth, controls: [
            ControlAddress(.volumeScalar): .init(value: 1, writable: false),
        ])
    }

    /// A device with only an input level.
    static func gainOnly(uid: String = "GAIN-1") -> Self {
        Self(uid: uid, name: "Gain Mic", channels: 1, controls: [ControlAddress(.volumeScalar): .init(value: 0.7)])
    }

    /// A device with only a mute switch.
    static func switchOnly(uid: String = "SW-1") -> Self {
        Self(uid: uid, name: "Switch Mic", channels: 1, controls: [ControlAddress(.muteSwitch): .init(value: 0)])
    }
}

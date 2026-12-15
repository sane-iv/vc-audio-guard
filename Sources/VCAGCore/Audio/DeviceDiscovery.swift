import CoreAudio

/// Enumerates input devices and reads their controls. Stateless.
public struct DeviceDiscovery: Sendable {
    public let hardware: any AudioHardware

    public init(hardware: any AudioHardware) {
        self.hardware = hardware
    }

    public struct Inventory: Sendable {
        public var devices: [AudioDevice] = []
        /// Devices with input streams whose UID could not be read, or whose UID
        /// is shared with another device. They cannot be tracked safely.
        public var unresolved: [AudioDeviceID] = []
        public var defaultInputUID: String?

        public func device(uid: String) -> AudioDevice? { devices.first { $0.uid == uid } }
    }

    /// `nil` when the HAL device list itself could not be read.
    public func inventory() -> Inventory? {
        guard let ids = hardware.deviceIDs() else { return nil }
        let defaultID = hardware.defaultInputDevice()
        var inventory = Inventory()
        var seen: [String: Int] = [:]
        for id in ids {
            guard let channels = hardware.inputChannelCount(of: id) else {
                inventory.unresolved.append(id)
                continue
            }
            guard channels > 0, hardware.isAlive(id) else { continue }
            guard let uid = hardware.uid(of: id) else {
                inventory.unresolved.append(id)
                continue
            }
            seen[uid, default: 0] += 1
            inventory.devices.append(describe(id, uid: uid, channels: channels, isDefault: id == defaultID))
        }
        // A UID must identify exactly one device or restoration could target the wrong one.
        let duplicates = Set(seen.filter { $0.value > 1 }.keys)
        if !duplicates.isEmpty {
            inventory.unresolved += inventory.devices.filter { duplicates.contains($0.uid) }.map(\.id)
            inventory.devices.removeAll { duplicates.contains($0.uid) }
        }
        inventory.defaultInputUID = inventory.devices.first(where: \.isDefaultInput)?.uid
        return inventory
    }

    /// Re-reads one device's controls.
    public func describe(_ id: AudioDeviceID, uid: String, channels: Int? = nil, isDefault: Bool? = nil) -> AudioDevice {
        let channelCount = channels ?? hardware.inputChannelCount(of: id) ?? 0
        let controls = ControlAddress.candidates(channelCount: channelCount).compactMap { address -> ControlSnapshot? in
            guard hardware.hasControl(address, on: id) else { return nil }
            return ControlSnapshot(address: address, value: hardware.read(address, on: id),
                                   writable: hardware.isSettable(address, on: id))
        }
        return AudioDevice(id: id, uid: uid, name: hardware.name(of: id) ?? uid, transport: hardware.transport(of: id),
                           inputChannelCount: channelCount,
                           isDefaultInput: isDefault ?? (hardware.defaultInputDevice() == id),
                           isRunningSomewhere: hardware.isRunningSomewhere(id), controls: controls)
    }
}

import CoreAudio
import AudioToolbox
import Foundation

/// The real HAL, through the public AudioObject API only.
public struct CoreAudioController: AudioHardware {
    public init() {}

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func global(_ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func scalar<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as: T.Type,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? where T: BitwiseCopyable {
        var address = Self.global(selector, scope: scope)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        let storage = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, storage) == noErr, size == expected else { return nil }
        return storage.load(as: T.self)
    }

    private func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = Self.global(selector)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let result = value.takeRetainedValue() as String
        return result.isEmpty ? nil : result
    }

    private func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = Self.global(selector, scope: scope)
        let stride = MemoryLayout<AudioObjectID>.stride
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        let capacity = size
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr, size <= capacity else { return nil }
        return Array(ids.prefix(Int(size) / stride))
    }

    // MARK: AudioHardware

    public func deviceIDs() -> [AudioDeviceID]? {
        objectList(Self.system, kAudioHardwarePropertyDevices)
    }

    public func defaultInputDevice() -> AudioDeviceID? {
        guard let id = scalar(Self.system, kAudioHardwarePropertyDefaultInputDevice, as: AudioDeviceID.self),
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    public func uid(of device: AudioDeviceID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }

    public func name(of device: AudioDeviceID) -> String? { string(device, kAudioObjectPropertyName) }

    public func transport(of device: AudioDeviceID) -> TransportType {
        scalar(device, kAudioDevicePropertyTransportType, as: UInt32.self).map(TransportType.init(coreAudio:)) ?? .unknown
    }

    public func inputChannelCount(of device: AudioDeviceID) -> Int? {
        var address = Self.global(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return nil }
        guard size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let capacity = size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(capacity),
                                                       alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        // The layout can change between the size query and the read, so
        // validate the buffer count against the bytes actually returned.
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr, size <= capacity,
              let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers), Int(size) >= offset,
              Int(list.pointee.mNumberBuffers) <= (Int(size) - offset) / MemoryLayout<AudioBuffer>.stride
        else { return nil }
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    public func isAlive(_ device: AudioDeviceID) -> Bool {
        (scalar(device, kAudioDevicePropertyDeviceIsAlive, as: UInt32.self) ?? 0) != 0
    }

    public func isRunningSomewhere(_ device: AudioDeviceID) -> Bool {
        (scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere, as: UInt32.self) ?? 0) != 0
    }

    public func hasControl(_ address: ControlAddress, on device: AudioDeviceID) -> Bool {
        var property = address.propertyAddress
        return AudioObjectHasProperty(device, &property)
    }

    public func isSettable(_ address: ControlAddress, on device: AudioDeviceID) -> Bool? {
        var property = address.propertyAddress
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &property, &settable) == noErr else { return nil }
        return settable.boolValue
    }

    public func read(_ address: ControlAddress, on device: AudioDeviceID) -> Double? {
        var property = address.propertyAddress
        guard AudioObjectHasProperty(device, &property) else { return nil }
        if address.kind == .muteSwitch {
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
                  size == MemoryLayout<UInt32>.size, value <= 1 else { return nil }
            return Double(value)
        }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<Float32>.size, value.isFinite, value >= 0, value <= 1 else { return nil }
        return Double(value)
    }

    public func write(_ value: Double, to address: ControlAddress, on device: AudioDeviceID) -> OSStatus {
        guard value.isFinite, value >= 0, value <= 1 else { return OSStatus(kAudioHardwareIllegalOperationError) }
        var property = address.propertyAddress
        if address.kind == .muteSwitch {
            var target: UInt32 = value >= 0.5 ? 1 : 0
            return AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &target)
        }
        var target = Float32(value)
        return AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<Float32>.size), &target)
    }

    public func addListener(_ property: ObservedProperty, on object: AudioObjectID, queue: DispatchQueue,
                            handler: @escaping @Sendable () -> Void) -> ListenerToken? {
        var address = property.propertyAddress
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr else { return nil }
        return ListenerToken(object: object, property: property, queue: queue, block: block)
    }

    public func removeListener(_ token: ListenerToken) {
        var address = token.property.propertyAddress
        _ = AudioObjectRemovePropertyListenerBlock(token.object, &address, token.queue, token.block)
    }

    public func processInputStates() -> [ProcessInputState]? {
        guard let processes = objectList(Self.system, kAudioHardwarePropertyProcessObjectList) else { return nil }
        return processes.compactMap { process in
            guard let pid = scalar(process, kAudioProcessPropertyPID, as: pid_t.self) else { return nil }
            let running = (scalar(process, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0
            return ProcessInputState(object: process, pid: pid, runningInput: running)
        }
    }

    // MARK: Diagnostics

    /// Processes currently capturing from any input (macOS 14+ process objects).
    /// Reads only metadata; never touches audio.
    public func capturingProcesses() -> [CapturingProcess] {
        guard let processes = objectList(Self.system, kAudioHardwarePropertyProcessObjectList) else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return processes.compactMap { process in
            guard let pid = scalar(process, kAudioProcessPropertyPID, as: pid_t.self), pid != ownPID,
                  (scalar(process, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0 else { return nil }
            return CapturingProcess(pid: pid, bundleID: string(process, kAudioProcessPropertyBundleID))
        }
    }
}

import CoreAudio
import XCTest
@testable import VCAGCore

final class MuteOperationsTests: XCTestCase {
    var hal: FakeAudioHardware!
    var store: InMemoryMuteStateStore!
    var ops: MuteOperations!

    let main = ControlAddress(.virtualMainVolume)
    let scalar = ControlAddress(.volumeScalar)
    let muteSwitch = ControlAddress(.muteSwitch)

    override func setUp() {
        hal = FakeAudioHardware()
        store = InMemoryMuteStateStore()
        ops = MuteOperations(hardware: hal, store: store)
    }

    private func device(_ id: AudioDeviceID) -> AudioDevice {
        DeviceDiscovery(hardware: hal).inventory()!.devices.first { $0.id == id }!
    }

    // MARK: Mute and restore round trip

    func testMuteBuiltInSetsSwitchAndZeroGainAndSavesOriginals() throws {
        hal.add(10, .builtIn(volume: 0.507), isDefault: true)
        let result = ops.mute(device(10))
        XCTAssertEqual(result.outcome, .muted)
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
        XCTAssertEqual(hal.value(10, scalar), 0)
        XCTAssertEqual(hal.value(10, main), 0)
        // The mute switch is written first.
        XCTAssertEqual(hal.writes.first?.1, muteSwitch)
        let record = try XCTUnwrap(try store.load()["BuiltInMicrophoneDevice"])
        XCTAssertEqual(record.phase, .muted)
        XCTAssertEqual(record.originals[muteSwitch.key], 0)
        XCTAssertEqual(record.originals[scalar.key], 0.507)
    }

    func testRestoreReturnsExactOriginalLevels() throws {
        hal.add(10, .builtIn(volume: 0.507), isDefault: true)
        _ = ops.mute(device(10))
        let result = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(result.outcome, .restored)
        XCTAssertEqual(hal.value(10, muteSwitch), 0)
        XCTAssertEqual(try XCTUnwrap(hal.value(10, scalar)), 0.507, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(hal.value(10, main)), 0.507, accuracy: 1e-9)
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testRestoreWritesGainsBeforeMuteSwitch() {
        hal.add(10, .builtIn(), isDefault: true)
        _ = ops.mute(device(10))
        hal.clearWriteLog()
        _ = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(hal.writes.last?.1, muteSwitch, "the switch opens last")
        XCTAssertTrue(hal.writes.dropLast().allSatisfy { $0.1.kind.isGain })
    }

    func testPerChannelGainsRestoreTheirOwnBalance() {
        hal.add(20, .usbStereo(left: 0.8, right: 0.6), isDefault: true)
        XCTAssertEqual(ops.mute(device(20)).outcome, .muted)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 2)), 0)
        XCTAssertEqual(ops.restore(uid: "USB-1", device: device(20)).outcome, .restored)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0.8)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 2)), 0.6)
    }

    func testRemutingDoesNotOverwriteFirstSnapshot() throws {
        hal.add(10, .builtIn(volume: 0.5), isDefault: true)
        _ = ops.mute(device(10))
        // Another app raises the gain while muted; the mute is re-applied.
        hal.externalSet(10, scalar, 0.9)
        hal.externalSet(10, main, 0.9)
        XCTAssertEqual(ops.mute(device(10)).outcome, .muted)
        XCTAssertEqual(try store.load()["BuiltInMicrophoneDevice"]?.originals[scalar.key], 0.5)
        _ = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(hal.value(10, scalar), 0.5)
    }

    // MARK: Pre-existing user state

    func testFullyClosedDeviceIsLeftUntouchedAndNeverRestored() throws {
        hal.add(10, .builtIn(volume: 0, muted: 1), isDefault: true)
        let result = ops.mute(device(10))
        XCTAssertEqual(result.outcome, .alreadyMuted)
        XCTAssertTrue(hal.writes.isEmpty)
        XCTAssertTrue(try store.load().isEmpty)
        XCTAssertEqual(ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10)).outcome, .nothingToRestore)
        XCTAssertEqual(hal.value(10, scalar), 0)
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
    }

    func testLevelZeroAloneIsNotTreatedAsMuted() throws {
        // Measured: a built-in mic at level 0 still captures. The switch must be engaged,
        // and the user's own level 0 must survive the restore.
        hal.add(10, .builtIn(volume: 0, muted: 0), isDefault: true)
        XCTAssertEqual(device(10).silence, .levelOnly)
        XCTAssertEqual(ops.mute(device(10)).outcome, .muted)
        XCTAssertEqual(try store.load()["BuiltInMicrophoneDevice"]?.originals, [muteSwitch.key: 0])
        _ = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(hal.value(10, muteSwitch), 0)
        XCTAssertEqual(hal.value(10, scalar), 0)
    }

    func testUserMuteSwitchIsPreservedWhenGainWasOpen() throws {
        // Switch engaged by the user, but gain still open: switch alone isn't trusted.
        hal.add(10, .builtIn(volume: 0.4, muted: 1), isDefault: true)
        XCTAssertEqual(ops.mute(device(10)).outcome, .muted)
        let record = try XCTUnwrap(try store.load()["BuiltInMicrophoneDevice"])
        XCTAssertNil(record.originals[muteSwitch.key], "the switch was not changed, so it is not owed back")
        _ = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(hal.value(10, muteSwitch), 1, "the user's own mute switch stays engaged")
        XCTAssertEqual(hal.value(10, scalar), 0.4)
    }

    func testSwitchOnlyDeviceAlreadyEngagedIsLeftAlone() {
        var dev = FakeAudioHardware.Device.switchOnly()
        dev.controls[muteSwitch]?.value = 1
        hal.add(30, dev, isDefault: true)
        XCTAssertEqual(ops.mute(device(30)).outcome, .alreadyMuted)
        XCTAssertTrue(hal.writes.isEmpty)
    }

    // MARK: Unsupported and misbehaving drivers

    func testUnsupportedDeviceReportsUnsupportedAndWritesNothing() throws {
        hal.add(40, .bluetoothNoControls(), isDefault: true)
        XCTAssertEqual(device(40).capability, .unsupported)
        XCTAssertEqual(ops.mute(device(40)).outcome, .unsupported)
        XCTAssertTrue(hal.writes.isEmpty)
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testSwitchOnlyDeviceIsVerifiedByItsSwitch() {
        hal.add(30, .switchOnly(), isDefault: true)
        XCTAssertEqual(ops.mute(device(30)).outcome, .muted)
        XCTAssertEqual(ops.restore(uid: "SW-1", device: device(30)).outcome, .restored)
        XCTAssertEqual(hal.value(30, muteSwitch), 0)
    }

    func testGainOnlyDeviceIsLevelOnlyNotVerified() {
        hal.add(31, .gainOnly(), isDefault: true)
        XCTAssertEqual(device(31).capability, .gainOnly)
        XCTAssertEqual(ops.mute(device(31)).outcome, .levelOnly)
        XCTAssertFalse(DeviceMuteOutcome.levelOnly.isVerifiedSilent)
        XCTAssertEqual(hal.value(31, scalar), 0)
    }

    func testRefusedSwitchWithZeroedGainIsNotSilenced() {
        var dev = FakeAudioHardware.Device.builtIn()
        dev.controls[muteSwitch]?.refuses = true
        hal.add(10, dev, isDefault: true)
        guard case .notSilenced = ops.mute(device(10)).outcome else { return XCTFail() }
    }

    func testDriverThatIgnoresWritesIsNotReportedMutedButStaysOwed() throws {
        var dev = FakeAudioHardware.Device.usbStereo()
        dev.controls[ControlAddress(.volumeScalar, element: 1)]?.ignoresWrites = true
        hal.add(20, dev, isDefault: true)
        let result = ops.mute(device(20))
        guard case .notSilenced = result.outcome else { return XCTFail("got \(result.outcome)") }
        // noErr was returned, so the control stays recorded in case the driver applies it late.
        XCTAssertNotNil(try store.load()["USB-1"]?.originals[ControlAddress(.volumeScalar, element: 1).key])
    }

    func testRefusedWriteIsReportedAsFailureAndForgotten() throws {
        var dev = FakeAudioHardware.Device.builtIn()
        dev.controls[main]?.refuses = true
        dev.controls[scalar]?.refuses = true
        dev.controls[muteSwitch]?.refuses = true
        hal.add(10, dev, isDefault: true)
        guard case .failed = ops.mute(device(10)).outcome else { return XCTFail() }
        XCTAssertTrue(try store.load().isEmpty, "nothing changed, so nothing is owed")
    }

    func testSmallReboundGainIsCorrected() {
        var dev = FakeAudioHardware.Device.usbStereo()
        dev.controls[ControlAddress(.volumeScalar, element: 1)]?.reboundTo = 0.004
        hal.add(20, dev, isDefault: true)
        XCTAssertEqual(ops.mute(device(20)).outcome, .muted)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0)
    }

    func testZeroMainGainCoversReadOnlyChannelMeter() {
        // Master gain writable and zeroed covers a read-only channel meter.
        let dev = FakeAudioHardware.Device(uid: "M", name: "Mixer", channels: 1, controls: [
            ControlAddress(.volumeScalar): .init(value: 0.7),
            ControlAddress(.volumeScalar, element: 1): .init(value: 1, writable: false),
        ])
        hal.add(50, dev, isDefault: true)
        XCTAssertEqual(ops.mute(device(50)).outcome, .levelOnly, "no switch: level 0 is the best available")
        XCTAssertTrue(device(50).gainsClosed)
    }

    // MARK: External changes, disconnects and crash-style reloads

    func testExternalChangeAfterMuteIsRespectedOnRestore() {
        hal.add(10, .builtIn(volume: 0.5), isDefault: true)
        _ = ops.mute(device(10))
        // The user raised the level elsewhere while we were muted, and did not re-mute.
        hal.externalSet(10, scalar, 0.3)
        hal.externalSet(10, main, 0.3)
        let result = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(result.outcome, .restored)
        XCTAssertEqual(Set(result.keptExternal), [scalar, main])
        XCTAssertEqual(hal.value(10, scalar), 0.3)
        XCTAssertEqual(hal.value(10, muteSwitch), 0, "the switch we set is still restored")
    }

    func testDisconnectedDeviceStaysOwedAndIsRestoredOnReconnectWithNewID() throws {
        hal.add(20, .usbStereo(), isDefault: true)
        _ = ops.mute(device(20))
        hal.remove(20)
        XCTAssertEqual(ops.restore(uid: "USB-1", device: nil).outcome, .pendingReconnect)
        XCTAssertNotNil(try store.load()["USB-1"])
        // It comes back with a different AudioDeviceID, still muted (driver kept state).
        var back = FakeAudioHardware.Device.usbStereo(left: 0, right: 0)
        back.controls[muteSwitch]?.value = 1
        hal.add(21, back)
        XCTAssertEqual(ops.restore(uid: "USB-1", device: device(21)).outcome, .restored)
        XCTAssertEqual(hal.value(21, ControlAddress(.volumeScalar, element: 1)), 0.8)
        XCTAssertEqual(hal.value(21, muteSwitch), 0)
    }

    func testReconnectedDeviceThatResetItselfIsNotOverwritten() throws {
        hal.add(20, .usbStereo(), isDefault: true)
        _ = ops.mute(device(20))
        hal.remove(20)
        // Driver reset to factory levels on reconnect: not our target, so keep it.
        hal.add(22, .usbStereo(left: 1, right: 1))
        let result = ops.restore(uid: "USB-1", device: device(22))
        XCTAssertEqual(result.outcome, .restored)
        XCTAssertEqual(hal.value(22, ControlAddress(.volumeScalar, element: 1)), 1)
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testRecordFromCrashedProcessIsRestoredByANewInstance() throws {
        hal.add(10, .builtIn(volume: 0.6), isDefault: true)
        _ = ops.mute(device(10))
        // A new process (app relaunch or watchdog) with only the persisted store.
        let survivor = MuteOperations(hardware: hal, store: store)
        XCTAssertEqual(survivor.restore(uid: "BuiltInMicrophoneDevice", device: device(10)).outcome, .restored)
        XCTAssertEqual(hal.value(10, scalar), 0.6)
    }

    func testApplyingPhaseRecordBeforeAnyWriteRestoresNothingHarmful() throws {
        hal.add(10, .builtIn(volume: 0.6), isDefault: true)
        // Crash between the write-ahead save and the first HAL write.
        try store.update { $0["BuiltInMicrophoneDevice"] = MuteRecord(
            uid: "BuiltInMicrophoneDevice", name: "Mic",
            originals: [self.scalar.key: 0.6, self.main.key: 0.6, self.muteSwitch.key: 0], phase: .applying) }
        XCTAssertEqual(ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10)).outcome, .restored)
        XCTAssertTrue(hal.writes.isEmpty)
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testRestoreFailureKeepsOutstandingControlsForRetry() throws {
        hal.add(10, .builtIn(volume: 0.6), isDefault: true)
        _ = ops.mute(device(10))
        hal.mutate(10) { $0.controls[self.muteSwitch]?.refuses = true }
        let result = ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10))
        XCTAssertEqual(result.outcome, .partial(outstanding: [muteSwitch.key]))
        XCTAssertEqual(try store.load()["BuiltInMicrophoneDevice"]?.originals, [muteSwitch.key: 0])
        hal.mutate(10) { $0.controls[self.muteSwitch]?.refuses = false }
        XCTAssertEqual(ops.restore(uid: "BuiltInMicrophoneDevice", device: device(10)).outcome, .restored)
    }

    func testWriteAheadRecordExistsBeforeFirstHALWrite() throws {
        final class SpyHAL: AudioHardware, @unchecked Sendable {
            let inner: FakeAudioHardware
            let store: InMemoryMuteStateStore
            var recordPresentAtFirstWrite: Bool?
            init(_ inner: FakeAudioHardware, _ store: InMemoryMuteStateStore) { self.inner = inner; self.store = store }
            func deviceIDs() -> [AudioDeviceID]? { inner.deviceIDs() }
            func defaultInputDevice() -> AudioDeviceID? { inner.defaultInputDevice() }
            func uid(of d: AudioDeviceID) -> String? { inner.uid(of: d) }
            func name(of d: AudioDeviceID) -> String? { inner.name(of: d) }
            func transport(of d: AudioDeviceID) -> TransportType { inner.transport(of: d) }
            func inputChannelCount(of d: AudioDeviceID) -> Int? { inner.inputChannelCount(of: d) }
            func isAlive(_ d: AudioDeviceID) -> Bool { inner.isAlive(d) }
            func isRunningSomewhere(_ d: AudioDeviceID) -> Bool { inner.isRunningSomewhere(d) }
            func hasControl(_ a: ControlAddress, on d: AudioDeviceID) -> Bool { inner.hasControl(a, on: d) }
            func isSettable(_ a: ControlAddress, on d: AudioDeviceID) -> Bool? { inner.isSettable(a, on: d) }
            func read(_ a: ControlAddress, on d: AudioDeviceID) -> Double? { inner.read(a, on: d) }
            func write(_ v: Double, to a: ControlAddress, on d: AudioDeviceID) -> OSStatus {
                if recordPresentAtFirstWrite == nil { recordPresentAtFirstWrite = (try? store.load())?.isEmpty == false }
                return inner.write(v, to: a, on: d)
            }
            func addListener(_ p: ObservedProperty, on o: AudioObjectID, queue: DispatchQueue,
                             handler: @escaping @Sendable () -> Void) -> ListenerToken? { nil }
            func removeListener(_ t: ListenerToken) {}
            func processInputStates() -> [ProcessInputState]? { inner.processInputStates() }
        }
        hal.add(10, .builtIn(), isDefault: true)
        let spy = SpyHAL(hal, store)
        let spyOps = MuteOperations(hardware: spy, store: store)
        _ = spyOps.mute(DeviceDiscovery(hardware: spy).inventory()!.devices[0])
        XCTAssertEqual(spy.recordPresentAtFirstWrite, true)
    }

    func testDeviceSwapUnderSameIDIsDetected() {
        hal.add(10, .builtIn(), isDefault: true)
        _ = ops.mute(device(10))
        let stale = device(10)
        hal.remove(10)
        hal.add(10, .usbStereo(uid: "OTHER"))
        XCTAssertEqual(ops.restore(uid: "BuiltInMicrophoneDevice", device: stale).outcome, .pendingReconnect,
                       "an ID reused by a different device must not receive another device's levels")
    }
}

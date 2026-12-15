import CoreAudio
import XCTest
@testable import VCAGCore

final class MicrophoneManagerTests: XCTestCase {
    var hal: FakeAudioHardware!
    var store: InMemoryMuteStateStore!
    let scalar = ControlAddress(.volumeScalar)
    let system = AudioObjectID(kAudioObjectSystemObject)

    override func setUp() {
        hal = FakeAudioHardware()
        store = InMemoryMuteStateStore()
    }

    private func manager(_ selection: MicrophoneSelection = .defaultInput) -> MicrophoneManager {
        MicrophoneManager(hardware: hal, store: store, selection: selection, coalesceDelay: .milliseconds(5))
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

    func testDefaultSelectionMutesOnlyTheDefaultInput() async {
        hal.add(10, .builtIn(), isDefault: true)
        hal.add(20, .usbStereo())
        let mic = manager()
        await mic.start()
        let status = await mic.mute()
        XCTAssertEqual(status.state, .muted)
        XCTAssertEqual(hal.value(10, scalar), 0)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0.8)
        let after = await mic.unmute()
        XCTAssertEqual(after.state, .active)
        XCTAssertEqual(hal.value(10, scalar), 0.5)
    }

    func testAllDevicesSelection() async {
        hal.add(10, .builtIn(), isDefault: true)
        hal.add(20, .usbStereo())
        let mic = manager(.allDevices)
        await mic.start()
        let status = await mic.mute()
        XCTAssertEqual(status.state, .muted)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 2)), 0)
    }

    func testSpecificSelection() async {
        hal.add(10, .builtIn(), isDefault: true)
        hal.add(20, .usbStereo())
        let mic = manager(.specific(["USB-1"]))
        await mic.start()
        _ = await mic.mute()
        XCTAssertEqual(hal.value(10, scalar), 0.5)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0)
    }

    func testUnsupportedDefaultIsReportedNotClaimedMuted() async {
        hal.add(40, .bluetoothNoControls(), isDefault: true)
        let mic = manager()
        await mic.start()
        let status = await mic.mute()
        guard case .unsupported = status.state else { return XCTFail("got \(status.state)") }
    }

    func testMixedSupportIsPartial() async {
        hal.add(10, .builtIn(), isDefault: true)
        hal.add(40, .bluetoothNoControls())
        let mic = manager(.allDevices)
        await mic.start()
        let status = await mic.mute()
        guard case .partiallyMuted = status.state else { return XCTFail("got \(status.state)") }
    }

    func testGainOnlyIsPartialNotGreen() async {
        hal.add(31, .gainOnly(), isDefault: true)
        let mic = manager()
        await mic.start()
        let status = await mic.mute()
        guard case .partiallyMuted = status.state else { return XCTFail("got \(status.state)") }
    }

    func testNoInputIsUnavailable() async {
        let mic = manager()
        let status = await mic.start()
        XCTAssertEqual(status.state, .unavailable)
    }

    func testDeviceListFailureIsAnError() async {
        hal.deviceListReadable = false
        let status = await manager().start()
        guard case .error = status.state else { return XCTFail("got \(status.state)") }
    }

    func testExternalRaiseWhileMutedIsReapplied() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        hal.externalSet(10, scalar, 0.7)
        hal.externalSet(10, ControlAddress(.virtualMainVolume), 0.7)
        hal.fire(.control(scalar), on: 10)
        await settle()
        XCTAssertEqual(hal.value(10, scalar), 0)
        let state = await mic.status.state
        XCTAssertEqual(state, .muted)
        // The original level, not the external one, comes back.
        _ = await mic.unmute()
        XCTAssertEqual(hal.value(10, scalar), 0.5)
    }

    func testFightingAppIsRateLimitedAndReported() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        for _ in 0..<(MicrophoneManager.reapplyLimit + 2) {
            hal.externalSet(10, scalar, 0.7)
            hal.externalSet(10, ControlAddress(.virtualMainVolume), 0.7)
            hal.fire(.control(scalar), on: 10)
            await settle()
        }
        let status = await mic.status
        guard case .partiallyMuted = status.state else { return XCTFail("got \(status.state)") }
        XCTAssertTrue(status.warnings.contains { $0.contains("keeps raising") })
    }

    func testListenerEchoOfOwnWritesCausesNoExtraWrites() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        let writesAfterMute = hal.writes.count
        for _ in 0..<5 { hal.fire(.control(scalar), on: 10) }
        await settle()
        XCTAssertEqual(hal.writes.count, writesAfterMute, "desired == actual, so nothing is written")
    }

    func testNewDefaultInputIsMutedAndOldOneHeldUntilUnmute() async {
        hal.add(10, .builtIn(), isDefault: true)
        hal.add(20, .usbStereo())
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        hal.defaultInput = 20
        hal.fire(.defaultInput, on: system)
        await settle()
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0)
        XCTAssertEqual(hal.value(10, scalar), 0, "old default stays held")
        _ = await mic.unmute()
        XCTAssertEqual(hal.value(10, scalar), 0.5)
        XCTAssertEqual(hal.value(20, ControlAddress(.volumeScalar, element: 1)), 0.8)
    }

    func testReconnectWhileMutedIsReMuted() async {
        hal.add(20, .usbStereo(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        hal.remove(20)
        hal.fire(.deviceList, on: system)
        await settle()
        // Comes back reset to factory gain.
        hal.add(21, .usbStereo(left: 1, right: 1), isDefault: true)
        hal.fire(.deviceList, on: system)
        await settle()
        XCTAssertEqual(hal.value(21, ControlAddress(.volumeScalar, element: 1)), 0)
        let state = await mic.status.state
        XCTAssertEqual(state, .muted)
    }

    func testDeviceUnpluggedWhileMutedIsRestoredOnReconnectAfterUnmute() async throws {
        hal.add(20, .usbStereo(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        hal.remove(20)
        hal.fire(.deviceList, on: system)
        await settle()
        let status = await mic.unmute()
        XCTAssertEqual(status.pendingReconnectUIDs, ["USB-1"])
        var back = FakeAudioHardware.Device.usbStereo(left: 0, right: 0)
        back.controls[ControlAddress(.muteSwitch)]?.value = 1
        hal.add(23, back, isDefault: true)
        hal.fire(.deviceList, on: system)
        await settle()
        XCTAssertEqual(hal.value(23, ControlAddress(.volumeScalar, element: 1)), 0.8)
        let pending = await mic.status.pendingReconnectUIDs
        XCTAssertTrue(pending.isEmpty)
    }

    func testStartRestoresLeftoversFromCrashedRun() async {
        hal.add(10, .builtIn(volume: 0.42), isDefault: true)
        let crashed = manager()
        await crashed.start()
        _ = await crashed.mute()
        // No unmute, no stop: simulate the process dying. A new instance starts.
        let relaunched = manager()
        let status = await relaunched.start()
        XCTAssertEqual(status.state, .active)
        XCTAssertEqual(hal.value(10, scalar), 0.42)
    }

    func testExternalMuteWhileUnmutedIsReportedButNotTouched() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        hal.externalSet(10, ControlAddress(.muteSwitch), 1)
        hal.fire(.control(ControlAddress(.muteSwitch)), on: 10)
        await settle()
        let state = await mic.status.state
        XCTAssertEqual(state, .partiallyMuted("MacBook Pro Microphone muted outside VC Audio Guard"))
        XCTAssertTrue(hal.writes.isEmpty)
    }

    func testGainOnlyDeviceDoesNotTriggerReapplyLoop() async {
        hal.add(31, .gainOnly(), isDefault: true)
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        let writes = hal.writes.count
        for _ in 0..<8 { hal.fire(.control(scalar), on: 31); await settle() }
        XCTAssertEqual(hal.writes.count, writes)
        let warnings = await mic.status.warnings
        XCTAssertFalse(warnings.contains { $0.contains("keeps raising") })
    }

    func testStatusStreamDeliversUpdates() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        let stream = await mic.statusUpdates()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = await mic.mute()
        let next = await iterator.next()
        XCTAssertEqual(next?.state, .muted)
    }

    func testStopRemovesAllListeners() async {
        hal.add(10, .builtIn(), isDefault: true)
        let mic = manager()
        await mic.start()
        XCTAssertGreaterThan(hal.listenerCount, 0)
        await mic.stop()
        XCTAssertEqual(hal.listenerCount, 0)
    }
}

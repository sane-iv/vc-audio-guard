import CoreAudio
import XCTest
@testable import VCAGCore

/// The stale-mute write-back reproduced on hardware with `vcagctl voice-test --in-process`:
/// a voice-processing session that starts while the mute is held writes the mute back
/// when it ends, after VC Audio Guard has restored the device.
final class VoiceSessionGuardTests: XCTestCase {
    var hal: FakeAudioHardware!
    var store: InMemoryMuteStateStore!
    let muteSwitch = ControlAddress(.muteSwitch)
    let scalar = ControlAddress(.volumeScalar)
    let system = AudioObjectID(kAudioObjectSystemObject)
    /// A private aggregate with no input streams, as a voice-processing session creates.
    let aggregate = FakeAudioHardware.Device(uid: "VPAUAggregateAudioDevice-1", name: "VPAU", channels: 0,
                                             transport: .aggregate, controls: [:])

    override func setUp() {
        hal = FakeAudioHardware()
        store = InMemoryMuteStateStore()
        hal.add(10, .builtIn(), isDefault: true)
    }

    private func manager() -> MicrophoneManager {
        MicrophoneManager(hardware: hal, store: store, coalesceDelay: .milliseconds(5))
    }

    private func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private func startSession() {
        hal.add(500, aggregate)
        hal.fire(.deviceList, on: system)
    }

    private func endSession(writingBack: Bool) {
        if writingBack { hal.externalSet(10, muteSwitch, 1) }
        hal.fire(.control(muteSwitch), on: 10)
        hal.remove(500)
        hal.fire(.deviceList, on: system)
    }

    func testSessionWriteBackAfterRestoreIsRepaired() async {
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        startSession()
        await wait(50)
        let unmuted = await mic.unmute(origin: .automatic)
        XCTAssertEqual(unmuted.state, .active)
        endSession(writingBack: true)
        await wait(150)
        XCTAssertEqual(hal.value(10, muteSwitch), 0, "the stale mute must be cleared")
        XCTAssertEqual(hal.value(10, scalar), 0.5)
        let status = await mic.refresh()
        XCTAssertEqual(status.state, .active)
        let repairs = await mic.staleRepairs
        XCTAssertEqual(repairs, 1)
    }

    func testDeliberateMuteWithoutSessionEndIsRespected() async {
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        startSession()
        await wait(50)
        _ = await mic.unmute(origin: .automatic)
        // A headset button mutes the device while the session keeps running.
        hal.externalSet(10, muteSwitch, 1)
        hal.fire(.control(muteSwitch), on: 10)
        await wait(Int((MicrophoneManager.revertLag + 0.4) * 1000))
        XCTAssertEqual(hal.value(10, muteSwitch), 1, "a mute not tied to a session ending must be kept")
        let repairs = await mic.staleRepairs
        XCTAssertEqual(repairs, 0)
    }

    func testSessionStartedBeforeTheMuteIsNotGuarded() async {
        let mic = manager()
        await mic.start()
        startSession()
        await wait(30)
        _ = await mic.mute()
        _ = await mic.unmute(origin: .automatic)
        // Its snapshot was "open", so a later mute at its end would be someone else's.
        endSession(writingBack: true)
        await wait(150)
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
    }

    func testAutomaticUnmuteLeavesAnUnownedMuteAlone() async {
        hal.externalSet(10, muteSwitch, 1)
        let mic = manager()
        await mic.start()
        _ = await mic.mute(origin: .automatic)
        _ = await mic.unmute(origin: .automatic)
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
        XCTAssertEqual(hal.value(10, scalar), 0.5, "the level VC Audio Guard lowered is restored")
    }

    func testManualUnmuteOpensAnUnownedMuteSwitch() async {
        hal.externalSet(10, muteSwitch, 1)
        let mic = manager()
        await mic.start()
        let before = await mic.refresh()
        XCTAssertNotEqual(before.state, .active)
        let after = await mic.unmute(origin: .manual)
        XCTAssertEqual(hal.value(10, muteSwitch), 0)
        XCTAssertEqual(after.state, .active)
        XCTAssertFalse(after.notices.isEmpty)
    }
}

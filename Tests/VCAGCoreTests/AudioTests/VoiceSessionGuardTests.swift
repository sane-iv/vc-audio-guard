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
    /// The process object of the app that runs the voice-processing session.
    let sessionProcess: AudioObjectID = 900

    override func setUp() {
        hal = FakeAudioHardware()
        store = InMemoryMuteStateStore()
        hal.add(10, .builtIn(), isDefault: true)
        // An app that captures all the time (Discord-like) and the future session's process, idle.
        hal.setProcess(800, pid: 743, running: true)
        hal.setProcess(sessionProcess, pid: 4242, running: false)
    }

    private func manager() -> MicrophoneManager {
        MicrophoneManager(hardware: hal, store: store, coalesceDelay: .milliseconds(5))
    }

    private func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private func startSession() {
        hal.setProcess(sessionProcess, pid: 4242, running: true)
        hal.fire(.processRunningInput, on: sessionProcess)
    }

    /// As measured: the write-back and the process stopping input happen together.
    private func endSession(writingBack: Bool) {
        if writingBack { hal.externalSet(10, muteSwitch, 1) }
        hal.setProcess(sessionProcess, pid: 4242, running: false)
        hal.fire(.control(muteSwitch), on: 10)
        hal.fire(.processRunningInput, on: sessionProcess)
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

    func testDeliberateMuteNearAnUnrelatedStopIsRespected() async {
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        startSession()
        await wait(50)
        _ = await mic.unmute(origin: .automatic)
        // The user mutes; the session's process stops input 0.45 s later (a meter-style app).
        hal.externalSet(10, muteSwitch, 1)
        hal.fire(.control(muteSwitch), on: 10)
        await wait(450)
        hal.setProcess(sessionProcess, pid: 4242, running: false)
        hal.fire(.processRunningInput, on: sessionProcess)
        await wait(400)
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
    }

    func testAlwaysCapturingAppDoesNotArmTheGuard() async {
        let mic = manager()
        await mic.start()
        _ = await mic.mute()
        _ = await mic.unmute(origin: .automatic)
        // The Discord-like process was capturing before the mute; when it stops, a mute
        // appearing at the same time is not a session write-back VC Audio Guard caused.
        hal.externalSet(10, muteSwitch, 1)
        hal.setProcess(800, pid: 743, running: false)
        hal.fire(.control(muteSwitch), on: 10)
        hal.fire(.processRunningInput, on: 800)
        await wait(Int((MicrophoneManager.revertLag + 0.3) * 1000))
        XCTAssertEqual(hal.value(10, muteSwitch), 1)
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

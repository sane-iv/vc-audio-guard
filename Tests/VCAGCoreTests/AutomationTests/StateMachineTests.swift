import XCTest
@testable import VCAGCore

final class StateMachineTests: XCTestCase {
    typealias M = AutomationStateMachine

    /// Drives the machine like the engine does: runs timers immediately when asked.
    private struct Driver {
        var machine = M()
        var mic: [(Bool, ChangeOrigin)] = []
        var paused = 0
        var resumed = 0
        var pendingTimers: [M.Timer] = []

        init(_ configure: (inout AutomationConfig) -> Void = { _ in }) {
            var config = AutomationConfig()
            configure(&config)
            machine = M(config: config)
        }

        mutating func send(_ event: M.Event) {
            for effect in machine.handle(event) {
                switch effect {
                case .setMicrophone(let muted, let origin): mic.append((muted, origin))
                case .pauseMedia: paused += 1
                case .resumeMedia: resumed += 1
                case .startTimer(let timer, _): pendingTimers.append(timer)
                case .cancelTimer(let timer): pendingTimers.removeAll { $0 == timer }
                }
            }
        }

        mutating func fire(_ timer: M.Timer) {
            pendingTimers.removeAll { $0 == timer }
            send(.timerFired(timer))
        }

        var lastMic: Bool? { mic.last?.0 }
    }

    func testMediaStartMutesOnlyAfterDebounce() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1))
        XCTAssertTrue(d.mic.isEmpty, "no mute before debounce")
        XCTAssertEqual(d.machine.phase, .pendingMute)
        d.fire(.debounce)
        XCTAssertEqual(d.lastMic, true)
        XCTAssertEqual(d.mic.last?.1, .automatic)
        XCTAssertEqual(d.machine.phase, .mutedForMedia)
    }

    func testBriefBlipShorterThanDebounceNeverMutes() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1))
        d.send(.mediaChanged(activeCount: 0))
        XCTAssertFalse(d.pendingTimers.contains(.debounce))
        d.send(.timerFired(.debounce)) // stale firing is ignored
        XCTAssertTrue(d.mic.isEmpty)
    }

    func testStopUnmutesAfterDelayAndResumeCancels() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.mediaChanged(activeCount: 0))
        XCTAssertEqual(d.machine.phase, .pendingUnmute)
        XCTAssertEqual(d.mic.count, 1)
        // Playback resumes within the delay: stays muted, no toggle.
        d.send(.mediaChanged(activeCount: 1))
        XCTAssertFalse(d.pendingTimers.contains(.unmuteDelay))
        XCTAssertEqual(d.mic.count, 1)
        d.send(.mediaChanged(activeCount: 0))
        d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, false)
        XCTAssertEqual(d.mic.count, 2)
    }

    func testSecondSourceKeepsMutedUntilAllStop() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.mediaChanged(activeCount: 2))
        d.send(.mediaChanged(activeCount: 1))
        XCTAssertFalse(d.pendingTimers.contains(.unmuteDelay))
        XCTAssertEqual(d.mic.count, 1)
        d.send(.mediaChanged(activeCount: 0)); d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, false)
    }

    func testNoRepeatedCommandsForRepeatedEvents() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        for count in [1, 2, 3, 2, 1, 1] { d.send(.mediaChanged(activeCount: count)) }
        XCTAssertEqual(d.mic.count, 1)
    }

    func testManualUnmutePausesMediaFirstThenUnmutes() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        let effects = d.machine.handle(.manualUnmute)
        let pauseIndex = effects.firstIndex(of: .pauseMedia)
        let unmuteIndex = effects.firstIndex(of: .setMicrophone(muted: false, origin: .manual))
        XCTAssertNotNil(pauseIndex)
        XCTAssertNotNil(unmuteIndex)
        XCTAssertLessThan(pauseIndex!, unmuteIndex!)
    }

    func testManualUnmuteOverrideHoldsWhileMediaKeepsPlaying() {
        var d = Driver { $0.pauseMediaOnManualUnmute = false }
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.manualUnmute)
        XCTAssertEqual(d.lastMic, false)
        XCTAssertEqual(d.paused, 0)
        d.send(.mediaChanged(activeCount: 2))
        XCTAssertEqual(d.lastMic, false, "override holds")
        d.fire(.overrideExpiry)
        XCTAssertEqual(d.lastMic, true, "automation returns after the override")
    }

    func testNewPlaybackAfterManualUnmuteEndsOverride() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.manualUnmute)
        XCTAssertEqual(d.paused, 1)
        d.send(.mediaChanged(activeCount: 0)); d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, false)
        // The user presses play again.
        d.send(.mediaChanged(activeCount: 1))
        XCTAssertNil(d.machine.override)
        d.fire(.debounce)
        XCTAssertEqual(d.lastMic, true)
    }

    func testManualMuteKeepsMediaPlayingAndHoldsAfterMediaStops() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.manualMute)
        XCTAssertEqual(d.paused, 0)
        XCTAssertEqual(d.resumed, 0)
        XCTAssertEqual(d.mic.last?.1, .manual)
        d.send(.mediaChanged(activeCount: 0)); d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, true, "manual mute is not undone by media stopping")
        d.fire(.overrideExpiry)
        XCTAssertEqual(d.lastMic, true, "a manual mute stays after the override ends")
    }

    func testAutomationAdoptsAnExpiredManualMuteOnNextMedia() {
        var d = Driver()
        d.send(.manualMute)
        d.fire(.overrideExpiry)
        XCTAssertEqual(d.lastMic, true, "no surprise unmute when the override ends")
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        XCTAssertEqual(d.mic.count, 1, "already muted: no command")
        d.send(.mediaChanged(activeCount: 0)); d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, false, "automation now owns the mute and releases it")
    }

    func testManualMuteWithNoMediaThenManualUnmute() {
        var d = Driver()
        d.send(.manualMute)
        XCTAssertEqual(d.lastMic, true)
        d.send(.manualUnmute)
        XCTAssertEqual(d.lastMic, false)
        XCTAssertEqual(d.paused, 0, "nothing playing, nothing to pause")
    }

    func testResumeOnManualMuteOptionResumesWhatWePaused() {
        var d = Driver { $0.resumeMediaOnManualMute = true }
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.manualUnmute)
        d.send(.mediaChanged(activeCount: 0))
        d.send(.manualMute)
        XCTAssertEqual(d.resumed, 1)
    }

    func testPausingAutomationReleasesAutomaticMute() {
        var d = Driver()
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.setEnabled(false))
        XCTAssertEqual(d.lastMic, false)
        XCTAssertEqual(d.machine.phase, .paused)
        d.send(.mediaChanged(activeCount: 2))
        XCTAssertEqual(d.mic.count, 2, "no automatic changes while paused")
        d.send(.setEnabled(true))
        d.fire(.debounce)
        XCTAssertEqual(d.lastMic, true)
    }

    func testPausedAutomationDoesNotTouchManualMute() {
        var d = Driver { $0.overrideDuration = nil }
        d.send(.manualMute)
        d.send(.setEnabled(false))
        XCTAssertEqual(d.lastMic, true)
    }

    func testDisabledMuteRuleNeverMutes() {
        var d = Driver { $0.muteWhenMediaStarts = false }
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        XCTAssertTrue(d.mic.isEmpty)
    }

    func testDisabledUnmuteRuleStaysMuted() {
        var d = Driver { $0.unmuteWhenMediaStops = false }
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.mediaChanged(activeCount: 0)); d.fire(.unmuteDelay)
        XCTAssertEqual(d.lastMic, true)
    }

    func testOverrideUntilResumed() {
        var d = Driver { $0.overrideDuration = nil }
        d.send(.mediaChanged(activeCount: 1)); d.fire(.debounce)
        d.send(.manualUnmute)
        XCTAssertFalse(d.pendingTimers.contains(.overrideExpiry))
        XCTAssertNil(d.machine.overrideEndsAt)
        d.send(.resumeAutomation)
        XCTAssertNil(d.machine.override)
    }

    func testConfigChangeKeepsEnabledFlagAndAppliesTimings() {
        var d = Driver()
        d.send(.setEnabled(false))
        var config = AutomationConfig()
        config.playbackDebounce = 1.5
        config.enabled = true
        _ = d.machine.handle(.configChanged(config))
        XCTAssertFalse(d.machine.config.enabled, "enabled is changed only by setEnabled")
        XCTAssertEqual(d.machine.config.playbackDebounce, 1.5)
    }
}

import Foundation

public struct AutomationConfig: Codable, Equatable, Sendable {
    /// Automation running (false = "Pause automation").
    public var enabled = true
    public var muteWhenMediaStarts = true
    public var unmuteWhenMediaStops = true
    public var pauseMediaOnManualUnmute = true
    public var resumeMediaOnManualMute = false
    /// Media must play this long before it counts (brief blips are ignored).
    public var playbackDebounce: TimeInterval = 0.3
    /// Wait this long after the last media stops before unmuting.
    public var unmuteDelay: TimeInterval = 0.5
    /// How long a manual mute/unmute overrides automation. `nil` = until automation is resumed.
    public var overrideDuration: TimeInterval? = 120
    /// A manual unmute ends early when media starts playing again after having stopped.
    public var endUnmuteOverrideOnNewPlayback = true

    public init() {}
}

/// The automation state machine. Pure: events and time in, effects out.
/// The engine executes effects and feeds timer firings back as events.
///
/// It tracks the last microphone state it *commanded* and emits a command only
/// when the desired state differs, so it never toggles in a loop. External
/// device changes are not events here: `MicrophoneManager` holds the commanded
/// state against them.
public struct AutomationStateMachine: Sendable, Equatable {
    public enum Timer: String, Hashable, Sendable { case debounce, unmuteDelay, overrideExpiry }

    public enum Effect: Equatable, Sendable {
        case setMicrophone(muted: Bool, origin: ChangeOrigin)
        case pauseMedia
        case resumeMedia
        case startTimer(Timer, seconds: TimeInterval)
        case cancelTimer(Timer)
    }

    public enum Event: Equatable, Sendable {
        case mediaChanged(activeCount: Int)
        case timerFired(Timer)
        case manualMute
        case manualUnmute
        case resumeAutomation
        case setEnabled(Bool)
        case configChanged(AutomationConfig)
    }

    public enum Phase: String, Sendable {
        /// No counted media; microphone left alone or restored.
        case idle
        /// Media started; waiting out the debounce.
        case pendingMute
        /// Automation has the microphone muted for media.
        case mutedForMedia
        /// Media stopped; waiting out the unmute delay.
        case pendingUnmute
        /// A manual action is in control.
        case manualOverride
        /// Automation paused by the user.
        case paused
    }

    public private(set) var config: AutomationConfig
    public private(set) var activeCount = 0
    /// Debounced: media has been playing long enough to count.
    public private(set) var mediaConfirmed = false
    /// Manual override value (true = muted), if any.
    public private(set) var override: Bool?
    public private(set) var overrideEndsAt: Date?
    /// Last microphone state this machine commanded, and by whom.
    public private(set) var commanded: Bool?
    public private(set) var commandedOrigin: ChangeOrigin?
    private var running: Set<Timer> = []
    /// Media this app paused on a manual unmute (for the optional resume on manual mute).
    public private(set) var pausedMediaForUser = false

    public init(config: AutomationConfig = AutomationConfig()) {
        self.config = config
    }

    public var phase: Phase {
        if override != nil { return .manualOverride }
        if !config.enabled { return .paused }
        if running.contains(.debounce) { return .pendingMute }
        if running.contains(.unmuteDelay) { return .pendingUnmute }
        return mediaConfirmed && commanded == true ? .mutedForMedia : .idle
    }

    public mutating func handle(_ event: Event, now: Date = Date()) -> [Effect] {
        var effects: [Effect] = []
        switch event {
        case .mediaChanged(let count):
            let previous = activeCount
            activeCount = max(0, count)
            if previous == 0, activeCount > 0, override == false, config.endUnmuteOverrideOnNewPlayback {
                clearOverride(&effects)
            }
            if activeCount > 0 {
                cancel(.unmuteDelay, &effects)
                if !mediaConfirmed { start(.debounce, config.playbackDebounce, &effects) }
            } else {
                cancel(.debounce, &effects)
                if mediaConfirmed { start(.unmuteDelay, config.unmuteDelay, &effects) }
            }

        case .timerFired(let timer):
            guard running.remove(timer) != nil else { return [] }
            switch timer {
            case .debounce: if activeCount > 0 { mediaConfirmed = true }
            case .unmuteDelay: if activeCount == 0 { mediaConfirmed = false }
            case .overrideExpiry:
                override = nil
                overrideEndsAt = nil
            }

        case .manualMute:
            setOverride(true, now: now, &effects)
            if config.resumeMediaOnManualMute && pausedMediaForUser {
                effects.append(.resumeMedia)
                pausedMediaForUser = false
            }
            // A manual command is always issued, even if it matches the last one:
            // the user may be correcting an external change.
            commanded = nil

        case .manualUnmute:
            setOverride(false, now: now, &effects)
            if config.pauseMediaOnManualUnmute && activeCount > 0 {
                effects.append(.pauseMedia)
                pausedMediaForUser = true
            }
            commanded = nil

        case .resumeAutomation:
            clearOverride(&effects)
            config.enabled = true

        case .setEnabled(let enabled):
            config.enabled = enabled
            if enabled { clearOverride(&effects) }

        case .configChanged(var newConfig):
            newConfig.enabled = config.enabled
            config = newConfig
        }
        evaluate(&effects)
        return effects
    }

    /// What the microphone should be. `nil` = no opinion, leave it as it is.
    public var desired: Bool? {
        if let override { return override }
        let automaticMute = commanded == true && commandedOrigin == .automatic
        guard config.enabled else {
            // Pausing automation releases an automatic mute (fail-open).
            return automaticMute ? false : nil
        }
        if mediaConfirmed && config.muteWhenMediaStarts { return true }
        if !mediaConfirmed && automaticMute && config.unmuteWhenMediaStops { return false }
        return nil
    }

    private mutating func evaluate(_ effects: inout [Effect]) {
        guard let desired else { return }
        if desired == commanded {
            // After an override ends, media playing while already muted hands that mute to
            // automation, so it is released when the media stops.
            if override == nil && desired && mediaConfirmed { commandedOrigin = .automatic }
            return
        }
        let origin: ChangeOrigin = override != nil ? .manual : .automatic
        commanded = desired
        commandedOrigin = origin
        effects.append(.setMicrophone(muted: desired, origin: origin))
    }

    private mutating func setOverride(_ muted: Bool, now: Date, _ effects: inout [Effect]) {
        override = muted
        cancel(.overrideExpiry, &effects)
        if let duration = config.overrideDuration {
            overrideEndsAt = now.addingTimeInterval(duration)
            start(.overrideExpiry, duration, &effects)
        } else {
            overrideEndsAt = nil
        }
    }

    private mutating func clearOverride(_ effects: inout [Effect]) {
        guard override != nil else { return }
        override = nil
        overrideEndsAt = nil
        cancel(.overrideExpiry, &effects)
        // Re-evaluate from scratch against current media.
        if activeCount > 0 && !mediaConfirmed { start(.debounce, config.playbackDebounce, &effects) }
    }

    private mutating func start(_ timer: Timer, _ seconds: TimeInterval, _ effects: inout [Effect]) {
        guard !running.contains(timer) else { return }
        running.insert(timer)
        effects.append(.startTimer(timer, seconds: seconds))
    }

    private mutating func cancel(_ timer: Timer, _ effects: inout [Effect]) {
        guard running.remove(timer) != nil else { return }
        effects.append(.cancelTimer(timer))
    }
}

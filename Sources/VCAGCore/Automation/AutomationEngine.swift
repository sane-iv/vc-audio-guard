import Foundation
import Observation

public struct BrowserSession: Identifiable, Equatable, Sendable {
    public var id: String
    public var browser: BrowserKind
    public var connectedAt: Date
    public var lastMessage: Date
    public var extensionVersion: String?

    public init(id: String, browser: BrowserKind, connectedAt: Date, lastMessage: Date, extensionVersion: String? = nil) {
        self.id = id; self.browser = browser; self.connectedAt = connectedAt
        self.lastMessage = lastMessage; self.extensionVersion = extensionVersion
    }
}

/// Event-driven automation: browser reports in, microphone commands out.
/// Main-actor bound; Core Audio work happens inside `MicrophoneManager`'s own queue.
@MainActor
@Observable
public final class AutomationEngine {
    public private(set) var machine: AutomationStateMachine
    public private(set) var rules: RuleEvaluator
    public private(set) var monitor = PlaybackMonitor()
    public private(set) var activeSources: [MediaSource] = []
    public private(set) var sessions: [String: BrowserSession] = [:]
    public private(set) var microphone = MicrophoneStatus.initial
    public private(set) var bridgeError: String?
    public private(set) var lastManualAction: Date?
    /// Recent one-off events worth showing (newest last), e.g. a repaired stale mute.
    public private(set) var notices: [(date: Date, text: String)] = []

    @ObservationIgnored public let mic: MicrophoneManager
    @ObservationIgnored public let log: EventLog
    @ObservationIgnored private var bridge: BrowserBridge?
    @ObservationIgnored private var timers: [AutomationStateMachine.Timer: Task<Void, Never>] = [:]
    @ObservationIgnored private var effectChain: Task<Void, Never>?
    @ObservationIgnored private var housekeeping: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var pendingAcks: [String: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var commandCounter = 0
    @ObservationIgnored private var shuttingDown = false
    @ObservationIgnored public var onMicrophoneProblem: (@MainActor (MicrophoneState) -> Void)?
    @ObservationIgnored public var onQuitRequested: (@MainActor () -> Void)?
    /// Handles control actions that belong to the app's UI (`click`, `menu`); returns extra reply fields.
    @ObservationIgnored public var onAppControl: (@MainActor (ControlAction) -> [String: Any])?
    /// Called after each microphone command the automation issues.
    @ObservationIgnored public var onMicrophoneCommand: (@MainActor (_ muted: Bool, _ origin: ChangeOrigin) -> Void)?
    /// Periodic safety re-check of the device state while a mute is held.
    @ObservationIgnored public var safetyInterval: Duration = .seconds(60)

    public init(mic: MicrophoneManager, config: AutomationConfig = AutomationConfig(),
                rules: RuleEvaluator = RuleEvaluator(), log: EventLog) {
        self.mic = mic
        self.machine = AutomationStateMachine(config: config)
        self.rules = rules
        self.log = log
    }

    // MARK: Lifecycle

    public func start(bridgeSocket: URL? = VCAGPaths.bridgeSocket) async {
        let stream = await mic.statusUpdates()
        statusTask = Task { [weak self] in
            for await status in stream { self?.microphoneChanged(status) }
        }
        await mic.start()
        if let bridgeSocket {
            let bridge = BrowserBridge(socketURL: bridgeSocket) { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
            do {
                try bridge.start()
                self.bridge = bridge
                log.log(.browser, "Browser bridge listening")
            } catch {
                bridgeError = String(describing: error)
                log.log(.browser, "Browser bridge failed: \(error)")
            }
        }
        housekeeping = Task { [weak self] in
            var lastSafety = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                self.expireStale()
                if ContinuousClock.now - lastSafety >= self.safetyInterval {
                    lastSafety = .now
                    if self.microphone.wantsMute { await self.mic.reconcileNow() }
                }
            }
        }
    }

    /// Restores the microphone and stops, blocking the calling (main) thread for at most
    /// `timeout`. Safe inside `applicationShouldTerminate`: the microphone actor runs on its
    /// own queue and needs nothing from the main thread. If it times out, the watchdog restores.
    @discardableResult
    public func shutdownSynchronously(timeout: TimeInterval = 3) -> Bool {
        shuttingDown = true
        housekeeping?.cancel()
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        effectChain?.cancel()
        bridge?.stop()
        bridge = nil
        statusTask?.cancel()
        let mic = self.mic
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await mic.unmute(origin: .recovery)
            await mic.stop()
            done.signal()
        }
        let finished = done.wait(timeout: .now() + timeout) == .success
        log.log(.app, finished ? "Shutdown: microphone restored" : "Shutdown timed out; the watchdog will restore the microphone")
        return finished
    }

    // MARK: User actions

    /// The direct toggle (menu-bar click, hotkey). Anything other than a fully live microphone
    /// toggles towards live: a held mute, a partial mute, or a mute someone else left behind.
    public func toggleMicrophone() {
        if toggleWouldUnmute { manualUnmute() } else { manualMute() }
    }

    public var toggleWouldUnmute: Bool {
        if microphone.wantsMute { return true }
        switch microphone.state {
        case .active, .unavailable: return false
        default: return true
        }
    }

    public func manualMute() {
        lastManualAction = Date()
        log.log(.automation, "Manual mute")
        send(.manualMute)
    }

    public func manualUnmute() {
        lastManualAction = Date()
        log.log(.automation, "Manual unmute" + (machine.config.pauseMediaOnManualUnmute && machine.activeCount > 0 ? " (pausing media first)" : ""))
        send(.manualUnmute)
    }

    public func resumeAutomation() {
        log.log(.automation, "Automation resumed")
        send(.resumeAutomation)
    }

    public func setAutomationEnabled(_ enabled: Bool) {
        guard enabled != machine.config.enabled else { return }
        log.log(.automation, enabled ? "Automation enabled" : "Automation paused")
        send(.setEnabled(enabled))
    }

    public func update(config: AutomationConfig) {
        guard config != machine.config else { return }
        send(.configChanged(config))
        if config.enabled != machine.config.enabled { setAutomationEnabled(config.enabled) }
    }

    public func update(rules: RuleEvaluator) {
        guard rules != self.rules else { return }
        self.rules = rules
        recomputeActive()
    }

    // MARK: Browser events

    private func handle(_ event: BridgeEvent) {
        let now = Date()
        switch event {
        case .sessionStarted(let session, let browser):
            if sessions[session] == nil {
                log.log(.browser, "\(browser.displayName) connected")
                sessions[session] = BrowserSession(id: session, browser: browser, connectedAt: now, lastMessage: now)
            }
            monitor.sessionStarted(session, browser: browser, now: now)
        case .message(let session, let browser, let message):
            if sessions[session] == nil {
                sessions[session] = BrowserSession(id: session, browser: browser, connectedAt: now, lastMessage: now)
            }
            sessions[session]?.lastMessage = now
            switch message {
            case .extensionHello(let version):
                sessions[session]?.extensionVersion = version
            case .ack(let id, let paused):
                log.log(.browser, "\(browser.displayName) paused \(paused) media element(s)")
                pendingAcks.removeValue(forKey: "\(session)|\(id)")?.resume()
                pendingAcks.removeValue(forKey: "*|\(id)")?.resume()
            default:
                if monitor.apply(message, session: session, browser: browser, now: now) { recomputeActive() }
            }
        case .sessionEnded(let session):
            if let info = sessions.removeValue(forKey: session) { log.log(.browser, "\(info.browser.displayName) disconnected") }
            if monitor.disconnect(session) { recomputeActive() }
        case .rejected(let reason):
            log.log(.browser, "Rejected browser message: \(reason)")
        case .control(let action, let reply):
            var extra: [String: Any] = [:]
            switch action {
            case .toggle: toggleMicrophone()
            case .mute: manualMute()
            case .unmute: manualUnmute()
            case .resume: resumeAutomation()
            case .status: break
            case .click, .menu: extra = onAppControl?(action) ?? ["error": "no UI"]
            case .quit: DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.onQuitRequested?() } }
            }
            // Reply with the state *after* the action has run, re-read from the devices.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                await self?.effectChain?.value
                guard let self else { return }
                var fields: [String: Any] = ["state": String(describing: self.microphone.state), "wantsMute": self.microphone.wantsMute,
                                             "playing": self.activeSources.count, "automation": self.machine.config.enabled,
                                             "override": self.machine.override.map { $0 ? "muted" : "unmuted" } ?? "none",
                                             "devices": self.microphone.devices.filter(\.isTargeted).map { "\($0.name)=\($0.silence)" }]
                fields.merge(extra) { _, new in new }
                reply(fields)
            }
        }
    }

    private func expireStale() {
        let now = Date()
        if monitor.expire(now: now) {
            log.log(.browser, "Dropped stale playback reports")
            recomputeActive()
        }
        // Polling sessions (Safari) have no disconnect signal.
        for (id, session) in sessions where now.timeIntervalSince(session.lastMessage) > monitor.sourceTTL * 3 {
            sessions[id] = nil
        }
    }

    private func recomputeActive() {
        let active = rules.active(monitor.sources.values).sorted { $0.lastSeen < $1.lastSeen }
        let changed = active.count != activeSources.count
        activeSources = active
        if changed {
            log.log(.automation, "Playing media sources: \(active.count)")
            send(.mediaChanged(activeCount: active.count))
        }
    }

    // MARK: Effects

    private func send(_ event: AutomationStateMachine.Event) {
        let effects = machine.handle(event)
        guard !effects.isEmpty else { return }
        let previous = effectChain
        effectChain = Task { [weak self] in
            await previous?.value
            for effect in effects { await self?.perform(effect) }
        }
    }

    private func perform(_ effect: AutomationStateMachine.Effect) async {
        switch effect {
        case .startTimer(let timer, let seconds):
            timers[timer]?.cancel()
            timers[timer] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                guard !Task.isCancelled else { return }
                self?.timers[timer] = nil
                self?.send(.timerFired(timer))
            }
        case .cancelTimer(let timer):
            timers.removeValue(forKey: timer)?.cancel()
        case .setMicrophone(let muted, let origin):
            guard !shuttingDown else { return }
            log.log(.microphone, "\(origin.rawValue.capitalized) \(muted ? "mute" : "unmute")")
            let status = muted ? await mic.mute(origin: origin) : await mic.unmute(origin: origin)
            microphoneChanged(status)
            onMicrophoneCommand?(muted, origin)
        case .pauseMedia:
            await pauseAllMedia(timeout: .milliseconds(300))
        case .resumeMedia:
            bridge?.send(.resumeAll, id: nextCommandID())
        }
    }

    /// Asks every browser to pause, then waits briefly for acknowledgements.
    private func pauseAllMedia(timeout: Duration) async {
        guard let bridge, !sessions.isEmpty else { return }
        let id = nextCommandID()
        bridge.send(.pauseAll, id: id)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pendingAcks["*|\(id)"] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.pendingAcks.removeValue(forKey: "*|\(id)")?.resume()
            }
        }
    }

    private func nextCommandID() -> String {
        commandCounter += 1
        return "c\(commandCounter)"
    }

    private func microphoneChanged(_ status: MicrophoneStatus) {
        let previous = microphone.state
        microphone = status
        for notice in status.notices {
            log.log(.microphone, notice)
            notices.append((Date(), notice))
        }
        if notices.count > 5 { notices.removeFirst(notices.count - 5) }
        guard status.state != previous else { return }
        log.log(.microphone, "Microphone: \(status.state)")
        switch status.state {
        case .partiallyMuted, .unsupported, .error:
            onMicrophoneProblem?(status.state)
        default:
            break
        }
    }
}

#if DEBUG
extension AutomationEngine {
    /// Debug-only: puts the engine into a display state for UI snapshots. Performs no effects.
    public func setPreviewState(microphone: MicrophoneStatus, sources: [MediaSource], sessions: [BrowserSession],
                                manualOverride: Bool? = nil) {
        self.microphone = microphone
        self.activeSources = sources
        self.sessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        if let manualOverride { _ = machine.handle(manualOverride ? .manualMute : .manualUnmute) }
    }
}
#endif

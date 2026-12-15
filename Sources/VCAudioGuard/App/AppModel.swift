import AppKit
import Observation
import ServiceManagement
import UserNotifications
import VCAGCore

/// The app's single source of truth for the UI.
@MainActor
@Observable
final class AppModel {
    let log = EventLog()
    let engine: AutomationEngine
    var settings: AppSettings {
        didSet { if settings != oldValue { apply(settings, previous: oldValue) } }
    }
    private(set) var watchdog: HelperInstaller.WatchdogStatus = .notRegistered
    private(set) var configuredBrowsers: [BrowserKind] = []
    private(set) var hotKeyConflict = false
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var inventory: [AudioDevice] = []
    private(set) var started = false
    /// The pane the main window shows.
    var pane: Pane = .overview
    /// Opens the main window on a pane; set by the app delegate.
    @ObservationIgnored var showWindow: ((Pane) -> Void)?
    /// True on the very first launch of the app on this Mac.
    let isFirstLaunch: Bool
    var isBundled: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    @ObservationIgnored private var hotKey: HotKey?
    @ObservationIgnored private var lastNotified: MicrophoneState?

    init() {
        isFirstLaunch = !UserDefaults.standard.bool(forKey: "hasLaunched")
        UserDefaults.standard.set(true, forKey: "hasLaunched")
        let settings = AppSettings.load()
        self.settings = settings
        let mic = MicrophoneManager(selection: settings.selection)
        var config = settings.automation
        config.enabled = settings.startAutomationAutomatically ? true : settings.automation.enabled
        engine = AutomationEngine(mic: mic, config: config, rules: settings.rules, log: log)
    }

    // MARK: Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        log.log(.app, "VC Audio Guard \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") starting")
        await engine.mic.setPolicy(settings.mutePolicy)
        engine.onMicrophoneProblem = { [weak self] state in self?.notifyProblem(state) }
        engine.onQuitRequested = { NSApp.terminate(nil) }
        engine.onMicrophoneCommand = { [weak self] muted, origin in
            if origin == .automatic { self?.notifyAutomation(muted) }
        }
        if settings.notifyProblems || settings.notifyAutomation { requestNotificationPermission() }
        await engine.start()
        hotKey = HotKey { [weak self] in self?.engine.toggleMicrophone() }
        hotKeyConflict = !(hotKey?.register(settings.hotKey) ?? true)
        if isBundled {
            watchdog = HelperInstaller.installWatchdog(log: log)
            configuredBrowsers = HelperInstaller.installNativeMessaging(log: log)
            HelperInstaller.installExtensionCopies(log: log)
            Task {
                watchdog = await HelperInstaller.verifyWatchdog(log: log)
                log.log(.recovery, "Watchdog: \(watchdog.label)")
                // Keep checking: registration alone doesn't prove launchd can respawn it.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard !HelperInstaller.isWatchdogProcessRunning() else {
                        if watchdog != .running { watchdog = .running }
                        continue
                    }
                    log.log(.recovery, "Watchdog is not running; repairing")
                    watchdog = await HelperInstaller.verifyWatchdog(log: log)
                    log.log(.recovery, "Watchdog: \(watchdog.label)")
                }
            }
        } else {
            log.log(.app, "Not running from an app bundle; helpers not installed")
        }
        await refreshInventory()
    }

    func shutdown() {
        engine.shutdownSynchronously()
    }

    // MARK: Settings side effects

    private func apply(_ new: AppSettings, previous old: AppSettings) {
        new.save()
        if new.selection != old.selection { Task { await engine.mic.setSelection(new.selection) } }
        if new.mutePolicy != old.mutePolicy { Task { await engine.mic.setPolicy(new.mutePolicy) } }
        if new.automation != old.automation { engine.update(config: new.automation) }
        if new.rules != old.rules { engine.update(rules: new.rules) }
        if new.hotKey != old.hotKey { hotKeyConflict = !(hotKey?.register(new.hotKey) ?? true) }
        if (new.notifyProblems || new.notifyAutomation) && !(old.notifyProblems || old.notifyAutomation) {
            requestNotificationPermission()
        }
    }

    func resetSettings() {
        UserDefaults.standard.removeObject(forKey: AppSettings.key)
        settings = AppSettings()
        log.log(.app, "Settings reset to defaults")
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.log(.app, "Launch at login change failed: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func reinstallHelpers() {
        watchdog = HelperInstaller.installWatchdog(log: log)
        Task { watchdog = await HelperInstaller.verifyWatchdog(log: log) }
        configuredBrowsers = HelperInstaller.installNativeMessaging(log: log)
        HelperInstaller.installExtensionCopies(log: log)
    }

    func refreshWatchdogStatus() { watchdog = HelperInstaller.watchdogStatus() }

    private(set) var staleRepairs = 0
    func refreshRepairs() async { staleRepairs = await engine.mic.staleRepairs }

    var versionString: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "0"))"
    }

    /// A plain-text report for troubleshooting. Contains no audio and no browsing history
    /// beyond the host names currently playing.
    func copyDiagnosticReport() {
        let status = engine.microphone
        var lines = ["VC Audio Guard \(versionString)",
                     "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     "State: \(status.state)  wantsMute: \(status.wantsMute)  selection: \(settings.selection)  policy: \(settings.mutePolicy)",
                     "Automation: \(engine.machine.config.enabled ? "on" : "paused")  override: \(engine.machine.override.map { $0 ? "muted" : "unmuted" } ?? "none")",
                     "Watchdog: \(watchdog.label)  browsers configured: \(configuredBrowsers.map(\.displayName).joined(separator: ", "))",
                     "Connected browsers: \(Set(engine.sessions.values.map(\.browser.displayName)).sorted().joined(separator: ", "))",
                     "Playing sources: \(engine.activeSources.count)", "", "Devices:"]
        for device in inventory {
            lines.append("- \(device.name) [\(device.transport.rawValue)] default=\(device.isDefaultInput) capability=\(device.capability.rawValue) silence=\(device.silence)")
            for control in device.controls {
                lines.append("    \(control.address.description) = \(control.value.map { String(format: "%.4g", $0) } ?? "?") \(control.writable == true ? "RW" : "RO")")
            }
        }
        lines += status.warnings.map { "Warning: \($0)" }
        lines += ["", "Recent events:"] + log.recent.suffix(40).map { "\($0.date.formatted(date: .omitted, time: .standard)) [\($0.category.rawValue)] \($0.message)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    func refreshInventory() async {
        inventory = await engine.mic.inventory()?.devices ?? []
    }

    // MARK: Notifications

    /// Notifications need a real app bundle (the API raises outside one).
    private var canNotify: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }

    private func requestNotificationPermission() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    private func notifyProblem(_ state: MicrophoneState) {
        guard settings.notifyProblems, state != lastNotified else { return }
        lastNotified = state
        let body: String
        switch state {
        case .partiallyMuted(let why): body = "Not fully muted: \(why)"
        case .unsupported(let why): body = why
        case .error(let why): body = "Mute failed: \(why)"
        default: return
        }
        post(title: "Microphone warning", body: body)
    }

    func notifyAutomation(_ muted: Bool) {
        guard settings.notifyAutomation else { return }
        post(title: muted ? "Microphone muted" : "Microphone live", body: muted ? "Media is playing." : "Media stopped.")
    }

    private func post(title: String, body: String) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

// MARK: - Presentation helpers

extension MicrophoneState {
    enum Tone { case live, muted, warning, unavailable }

    var tone: Tone {
        switch self {
        case .active: .live
        case .muted: .muted
        case .partiallyMuted, .unsupported, .error: .warning
        case .unavailable: .unavailable
        }
    }

    var title: String {
        switch self {
        case .active: "Microphone Live"
        case .muted: "Microphone Muted"
        case .partiallyMuted: "Partially Muted"
        case .unsupported: "Can’t Mute This Microphone"
        case .unavailable: "No Microphone"
        case .error: "Mute Failed"
        }
    }

    var shortText: String {
        switch tone {
        case .live: "Live"
        case .muted: "Muted"
        case .warning: "Check Mic"
        case .unavailable: "No Mic"
        }
    }

    var detail: String? {
        switch self {
        case .partiallyMuted(let why), .unsupported(let why), .error(let why): why
        default: nil
        }
    }
}

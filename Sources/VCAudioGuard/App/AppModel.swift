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

    @ObservationIgnored private var hotKey: HotKey?
    @ObservationIgnored private var lastNotified: MicrophoneState?

    init() {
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
        if Bundle.main.bundleURL.pathExtension == "app" {
            watchdog = HelperInstaller.installWatchdog(log: log)
            configuredBrowsers = HelperInstaller.installNativeMessaging(log: log)
            HelperInstaller.installExtensionCopies(log: log)
            Task {
                watchdog = await HelperInstaller.verifyWatchdog(log: log)
                log.log(.recovery, "Watchdog: \(watchdog.label)")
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
        case .active: "Microphone live"
        case .muted: "Microphone muted"
        case .partiallyMuted: "Partially muted"
        case .unsupported: "Can't mute this microphone"
        case .unavailable: "No microphone"
        case .error: "Mute failed"
        }
    }

    var detail: String? {
        switch self {
        case .partiallyMuted(let why), .unsupported(let why), .error(let why): why
        default: nil
        }
    }
}

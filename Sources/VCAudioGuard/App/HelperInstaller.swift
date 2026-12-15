import CryptoKit
import Darwin
import Foundation
import ServiceManagement
import VCAGCore

/// Installs the pieces that live outside the app: the watchdog LaunchAgent,
/// the browser Native Messaging manifests and a stable copy of the extensions.
@MainActor
enum HelperInstaller {
    static let watchdogPlistName = "\(VCAGPaths.watchdogLabel).plist"
    static let firefoxExtensionID = "vcag@vcaudioguard.app"

    // MARK: Watchdog

    enum WatchdogStatus: Equatable {
        case running, requiresApproval, notRegistered, notFound, error(String)

        var label: String {
            switch self {
            case .running: "Running"
            case .requiresApproval: "Needs approval in Login Items"
            case .notRegistered: "Not installed"
            case .notFound: "Not found in app bundle"
            case .error(let message): "Error: \(message)"
            }
        }
    }

    static var watchdogService: SMAppService { SMAppService.agent(plistName: watchdogPlistName) }

    /// True if a VCAGWatchdog process from this bundle is alive (registration alone doesn't prove it).
    static func isWatchdogProcessRunning() -> Bool {
        let expected = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/VCAGWatchdog").resolvingSymlinksInPath().path
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(Int(max(filled, 0))).contains { pid in
            pid > 0 && RecoveryManager.executablePath(of: pid) == expected
        }
    }

    /// Verifies the watchdog actually started; retries once, then falls back to a user LaunchAgent.
    static func verifyWatchdog(log: EventLog) async -> WatchdogStatus {
        try? await Task.sleep(for: .seconds(3))
        if isWatchdogProcessRunning() { return .running }
        if watchdogService.status == .requiresApproval { return .requiresApproval }
        log.log(.recovery, "Watchdog registered but not running; registering again")
        try? await watchdogService.unregister()
        try? await Task.sleep(for: .milliseconds(500))
        try? watchdogService.register()
        try? await Task.sleep(for: .seconds(3))
        if isWatchdogProcessRunning() { return .running }
        log.log(.recovery, "Watchdog still not running; installing it as a user LaunchAgent instead")
        try? await watchdogService.unregister()
        let status = installLegacyAgent(log: log)
        try? await Task.sleep(for: .seconds(2))
        return isWatchdogProcessRunning() ? .running : (status == .running ? .error("not running") : status)
    }

    static func watchdogStatus() -> WatchdogStatus {
        if isWatchdogProcessRunning() { return .running }
        switch watchdogService.status {
        case .enabled: return .error("registered but not running")
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return legacyAgentLoaded() ? .running : .notRegistered
        case .notFound: return legacyAgentLoaded() ? .running : .notFound
        @unknown default: return .notRegistered
        }
    }

    /// Registers the watchdog with launchd. Falls back to a user LaunchAgent
    /// plist when SMAppService refuses (e.g. an unusual install location).
    @discardableResult
    static func installWatchdog(log: EventLog) -> WatchdogStatus {
        // launchd resolves the agent inside the bundle that registered it and pins the
        // binary's code signature at registration. If the app moved or was updated in place
        // (a new ad-hoc signature), the old registration can no longer spawn (EX_CONFIG), so
        // register again whenever the identity of this build differs.
        let identity = watchdogIdentity
        let key = "watchdogRegisteredIdentity"
        if watchdogService.status == .enabled, UserDefaults.standard.string(forKey: key) != identity {
            try? watchdogService.unregister()
            log.log(.recovery, "App moved or updated; re-registering the watchdog")
        }
        do {
            if watchdogService.status != .enabled { try watchdogService.register() }
            UserDefaults.standard.set(identity, forKey: key)
            log.log(.recovery, "Watchdog registered with launchd (SMAppService)")
            return watchdogStatus()
        } catch {
            log.log(.recovery, "SMAppService could not register the watchdog (\(error.localizedDescription)); using a user LaunchAgent")
            return installLegacyAgent(log: log)
        }
    }

    /// Location + build + watchdog binary size and date: changes with every move or update.
    static var watchdogIdentity: String {
        let bundle = Bundle.main.bundleURL
        let binary = bundle.appendingPathComponent("Contents/MacOS/VCAGWatchdog")
        let attributes = try? FileManager.default.attributesOfItem(atPath: binary.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(bundle.path)|\(build)|\(size)|\(Int(date))"
    }

    static func uninstallWatchdog(log: EventLog) {
        try? watchdogService.unregister()
        let plist = legacyAgentURL
        if FileManager.default.fileExists(atPath: plist.path) {
            runLaunchctl(["bootout", "gui/\(getuid())/\(VCAGPaths.watchdogLabel)"])
            try? FileManager.default.removeItem(at: plist)
        }
        log.log(.recovery, "Watchdog removed")
    }

    private static var legacyAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(watchdogPlistName)")
    }

    private static func installLegacyAgent(log: EventLog) -> WatchdogStatus {
        let program = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/VCAGWatchdog").path
        guard FileManager.default.isExecutableFile(atPath: program) else { return .notFound }
        let plist: [String: Any] = [
            "Label": VCAGPaths.watchdogLabel,
            "ProgramArguments": [program],
            "KeepAlive": true,
            "ThrottleInterval": 1,
            "RunAtLoad": true,
            "ProcessType": "Background",
        ]
        do {
            try FileManager.default.createDirectory(at: legacyAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: legacyAgentURL, options: .atomic)
            runLaunchctl(["bootout", "gui/\(getuid())/\(VCAGPaths.watchdogLabel)"])
            let status = runLaunchctl(["bootstrap", "gui/\(getuid())", legacyAgentURL.path])
            guard status == 0 else { return .error("launchctl bootstrap returned \(status)") }
            log.log(.recovery, "Watchdog installed as a user LaunchAgent")
            return .running
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private static func legacyAgentLoaded() -> Bool {
        FileManager.default.fileExists(atPath: legacyAgentURL.path)
            && runLaunchctl(["print", "gui/\(getuid())/\(VCAGPaths.watchdogLabel)"]) == 0
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: Native messaging

    struct BrowserTarget {
        let kind: BrowserKind
        /// Relative to ~/Library/Application Support. The browser counts as installed if `probe` exists.
        let manifestDirectory: String
        let probe: String
        let firefox: Bool
    }

    static let browserTargets: [BrowserTarget] = [
        .init(kind: .chrome, manifestDirectory: "Google/Chrome/NativeMessagingHosts", probe: "Google", firefox: false),
        .init(kind: .chromium, manifestDirectory: "Chromium/NativeMessagingHosts", probe: "Chromium", firefox: false),
        .init(kind: .brave, manifestDirectory: "BraveSoftware/Brave-Browser/NativeMessagingHosts", probe: "BraveSoftware", firefox: false),
        .init(kind: .edge, manifestDirectory: "Microsoft Edge/NativeMessagingHosts", probe: "Microsoft Edge", firefox: false),
        .init(kind: .vivaldi, manifestDirectory: "Vivaldi/NativeMessagingHosts", probe: "Vivaldi", firefox: false),
        .init(kind: .opera, manifestDirectory: "com.operasoftware.Opera/NativeMessagingHosts", probe: "com.operasoftware.Opera", firefox: false),
        .init(kind: .arc, manifestDirectory: "Arc/User Data/NativeMessagingHosts", probe: "Arc", firefox: false),
        .init(kind: .firefox, manifestDirectory: "Mozilla/NativeMessagingHosts", probe: "Mozilla", firefox: true),
    ]

    static var bundledExtensions: URL? { Bundle.main.resourceURL?.appendingPathComponent("Extensions", isDirectory: true) }
    static var installedExtensions: URL { VCAGPaths.supportDirectory.appendingPathComponent("Extensions", isDirectory: true) }

    /// The Chromium extension ID, derived from the public key in its manifest.
    static func chromiumExtensionID() -> String? {
        guard let manifestURL = bundledExtensions?.appendingPathComponent("chromium/manifest.json"),
              let data = try? Data(contentsOf: manifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = json["key"] as? String, let der = Data(base64Encoded: key) else { return nil }
        let digest = SHA256.hash(data: der)
        let letters = Array("abcdefghijklmnop")
        return digest.prefix(16).map { "\(letters[Int($0 >> 4)])\(letters[Int($0 & 0xF)])" }.joined()
    }

    /// Writes/refreshes manifests for installed browsers. Returns the browsers configured.
    @discardableResult
    static func installNativeMessaging(log: EventLog) -> [BrowserKind] {
        let host = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/vcag-nmhost").path
        guard FileManager.default.isExecutableFile(atPath: host) else {
            log.log(.browser, "Native host missing from the app bundle; browser integration unavailable")
            return []
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let chromiumID = chromiumExtensionID()
        var installed: [BrowserKind] = []
        for target in browserTargets {
            guard FileManager.default.fileExists(atPath: support.appendingPathComponent(target.probe).path) else { continue }
            var manifest: [String: Any] = ["name": VCAGPaths.nativeHostName, "description": "VC Audio Guard media bridge",
                                           "path": host, "type": "stdio"]
            if target.firefox {
                manifest["allowed_extensions"] = [firefoxExtensionID]
            } else {
                guard let chromiumID else { continue }
                manifest["allowed_origins"] = ["chrome-extension://\(chromiumID)/"]
            }
            let directory = support.appendingPathComponent(target.manifestDirectory, isDirectory: true)
            let file = directory.appendingPathComponent("\(VCAGPaths.nativeHostName).json")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                if (try? Data(contentsOf: file)) != data { try data.write(to: file, options: .atomic) }
                installed.append(target.kind)
            } catch {
                log.log(.browser, "Could not write native messaging manifest for \(target.kind.displayName): \(error.localizedDescription)")
            }
        }
        log.log(.browser, "Native messaging configured for: \(installed.map(\.displayName).joined(separator: ", "))")
        return installed
    }

    /// Removes VC Audio Guard's native messaging manifests (only files with our host name).
    static func uninstallNativeMessaging(log: EventLog) -> Int {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        var removed = 0
        for target in browserTargets {
            let file = support.appendingPathComponent(target.manifestDirectory, isDirectory: true)
                .appendingPathComponent("\(VCAGPaths.nativeHostName).json")
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        log.log(.browser, "Removed \(removed) native messaging manifest(s)")
        return removed
    }

    /// `VCAudioGuard --uninstall-helpers`: used by the uninstaller in the DMG. Restores anything
    /// still owed, then removes the watchdog, native messaging manifests and extension copies.
    /// Settings and logs are left for the uninstaller to remove only if the user agrees.
    static func uninstallAll() -> Int32 {
        let log = EventLog()
        let hardware = CoreAudioController()
        let store = FileMuteStateStore()
        let pass = RecoveryManager(operations: MuteOperations(hardware: hardware, store: store), log: log)
            .restoreOrphans(isAlive: { _ in false })
        print("Microphone: restored \(pass.restored.count) device(s)\(pass.pending.isEmpty ? "" : ", \(pass.pending.count) disconnected device(s) still owed")")
        uninstallWatchdog(log: log)
        print("Watchdog: removed")
        print("Browser support: removed \(uninstallNativeMessaging(log: log)) native messaging manifest(s)")
        try? FileManager.default.removeItem(at: installedExtensions)
        print("Extension copies: removed")
        return pass.pending.isEmpty ? 0 : 2
    }

    /// Copies the bundled extensions to a stable folder for "Load unpacked".
    static func installExtensionCopies(log: EventLog) {
        guard let source = bundledExtensions, FileManager.default.fileExists(atPath: source.path) else { return }
        let marker = installedExtensions.appendingPathComponent(".version")
        let version = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") + "-" +
            ((try? FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)?.timeIntervalSince1970.description ?? "")
        if (try? String(contentsOf: marker, encoding: .utf8)) == version { return }
        do {
            try? FileManager.default.removeItem(at: installedExtensions)
            try FileManager.default.createDirectory(at: installedExtensions.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: installedExtensions)
            try version.write(to: marker, atomically: true, encoding: .utf8)
            log.log(.browser, "Browser extensions copied to \(installedExtensions.path)")
        } catch {
            log.log(.browser, "Could not copy browser extensions: \(error.localizedDescription)")
        }
    }
}

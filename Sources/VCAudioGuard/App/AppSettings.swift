import Foundation
import VCAGCore

/// Everything the user can configure. Persisted locally as JSON in UserDefaults.
struct AppSettings: Codable, Equatable {
    // General
    var startAutomationAutomatically = true
    var showStatusText = false
    var hotKey: HotKeySpec? = .defaultToggle
    var notifyProblems = true
    var notifyAutomation = false

    // Microphone
    var selection: MicrophoneSelection = .defaultInput
    var mutePolicy: MutePolicy = .switchAndLevel
    var showVerification = true

    // Automation and browser rules
    var automation = AutomationConfig()
    var rules = RuleEvaluator()

    static let key = "settings.v1"

    init() {}

    /// Missing keys keep their defaults, so settings saved by an older or newer version
    /// load without being reset (1.0.0 settings are read unchanged by 1.1.0).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        startAutomationAutomatically = try c.decodeIfPresent(Bool.self, forKey: .startAutomationAutomatically) ?? d.startAutomationAutomatically
        showStatusText = try c.decodeIfPresent(Bool.self, forKey: .showStatusText) ?? d.showStatusText
        // A cleared shortcut is saved as a missing key, so missing means "none", as in 1.0.0.
        hotKey = try? c.decodeIfPresent(HotKeySpec.self, forKey: .hotKey)
        notifyProblems = try c.decodeIfPresent(Bool.self, forKey: .notifyProblems) ?? d.notifyProblems
        notifyAutomation = try c.decodeIfPresent(Bool.self, forKey: .notifyAutomation) ?? d.notifyAutomation
        selection = (try? c.decodeIfPresent(MicrophoneSelection.self, forKey: .selection)) ?? d.selection
        mutePolicy = (try? c.decodeIfPresent(MutePolicy.self, forKey: .mutePolicy)) ?? d.mutePolicy
        showVerification = try c.decodeIfPresent(Bool.self, forKey: .showVerification) ?? d.showVerification
        automation = (try? c.decodeIfPresent(AutomationConfig.self, forKey: .automation)) ?? d.automation
        rules = (try? c.decodeIfPresent(RuleEvaluator.self, forKey: .rules)) ?? d.rules
    }

    static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: key) else { return AppSettings() }
        do { return try JSONDecoder().decode(AppSettings.self, from: data) } catch {
            // Damaged data falls back to defaults rather than failing to launch; keep a copy.
            defaults.set(data, forKey: key + ".unreadable")
            return AppSettings()
        }
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// A global shortcut as Carbon key code + modifier mask.
struct HotKeySpec: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var display: String

    /// ⌃⌥M
    static let defaultToggle = HotKeySpec(keyCode: 46, carbonModifiers: 0x1000 | 0x0800, display: "⌃⌥M")
}

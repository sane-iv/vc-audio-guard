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

    static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: key) else { return AppSettings() }
        do { return try JSONDecoder().decode(AppSettings.self, from: data) } catch {
            // A schema change or damage falls back to defaults rather than failing to launch.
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

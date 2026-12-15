import AppKit
import VCAGCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    private var launched = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        launchIfReady()
    }

    /// Called once both the model exists and the app finished launching (in either order).
    func launchIfReady() {
        guard !launched, let model else { return }
        launched = true
        // One instance only: two would fight over the microphone.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? VCAGPaths.appBundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            model.log.log(.app, "Another instance is running; exiting")
            NSApp.terminate(nil)
            return
        }
        Task { await model.start() }
    }

    /// Restore the microphone before quitting (fail-open), then quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let model, model.started { model.shutdown() }
        return .terminateNow
    }
}

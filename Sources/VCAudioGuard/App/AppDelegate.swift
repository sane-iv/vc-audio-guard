import AppKit
import VCAGCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var model: AppModel?
    private var statusItem: StatusItemController?
    private var mainWindow: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        // One instance only: two would fight over the microphone.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? VCAGPaths.appBundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            model.log.log(.app, "Another instance is running; exiting")
            others.first?.activate()
            NSApp.terminate(nil)
            return
        }
        self.model = model
        let window = MainWindowController(model: model)
        mainWindow = window
        model.showWindow = { [weak window] pane in window?.show(pane: pane) }
        statusItem = StatusItemController(model: model)
        model.engine.onAppControl = { [weak self] action in self?.statusItem?.handleControl(action) ?? [:] }
        Task {
            await model.start()
            if model.isFirstLaunch { window.show(pane: .overview) }
        }
    }

    /// Opening the app again (Finder, Spotlight, Launchpad) shows the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow?.show(pane: nil)
        return false
    }

    /// Restore the microphone before quitting (fail-open), then quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let model, model.started { model.shutdown() }
        return .terminateNow
    }
}

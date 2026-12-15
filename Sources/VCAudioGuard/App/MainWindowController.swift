import AppKit
import SwiftUI

/// The single app window: overview, settings and diagnostics in one sidebar.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show(pane: Pane?) {
        if let pane { model.pane = pane }
        let window = self.window ?? makeWindow()
        self.window = window
        if !window.isVisible { window.center() }
        // Show in the Dock and app switcher while the window is open, like other menu-bar utilities.
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeWindow() -> NSWindow {
        let root = MainView().environment(model)
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: controller)
        window.title = "VC Audio Guard"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 760, height: 540))
        window.setFrameAutosaveName("MainWindow")
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

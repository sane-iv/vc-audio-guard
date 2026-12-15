import AppKit

/// AppKit entry point. The menu-bar item is an `NSStatusItem` (see `StatusItemController`)
/// because a SwiftUI `MenuBarExtra` cannot toggle on left-click and show a menu on right-click.
@main
@MainActor
enum VCAGMain {
    static func main() {
        #if DEBUG
        UISnapshots.runIfRequested()
        #endif
        if CommandLine.arguments.contains("--uninstall-helpers") { exit(HelperInstaller.uninstallAll()) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

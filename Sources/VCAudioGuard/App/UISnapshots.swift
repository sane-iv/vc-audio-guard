#if DEBUG
import AppKit
import SwiftUI
import VCAGCore

/// Debug-only: `VCAudioGuard --render-ui <dir>` renders the menu popup in several states
/// (light and dark) to PNG files for design review, then exits.
@MainActor
enum UISnapshots {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--render-ui"), index + 1 < args.count else { return }
        let directory = URL(fileURLWithPath: args[index + 1])
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        func device(_ silence: SilenceEvidence, capability: MuteCapability = .fullControl, name: String = "MacBook Pro Microphone") -> DeviceStatus {
            DeviceStatus(uid: name, name: name, transport: .builtIn, isDefaultInput: true, isTargeted: true, capability: capability,
                         silence: silence, isOwned: silence == .closed, lastMute: nil, lastRestore: nil)
        }
        func status(_ state: MicrophoneState, wants: Bool, _ devices: [DeviceStatus]) -> MicrophoneStatus {
            MicrophoneStatus(state: state, wantsMute: wants, selection: .defaultInput, devices: devices,
                             defaultInputName: "MacBook Pro Microphone", pendingReconnectUIDs: [], warnings: [], updatedAt: Date())
        }
        func source(_ tab: Int, _ host: String, _ browser: BrowserKind) -> MediaSource {
            MediaSource(key: MediaSourceKey(session: "s", tabId: tab, frameId: 0, mediaId: "e1"), browser: browser, host: host,
                        muted: false, tabActive: true, lastSeen: Date())
        }
        let session = BrowserSession(id: "s", browser: .brave, connectedAt: Date(), lastMessage: Date())
        let scenarios: [(String, MicrophoneStatus, [MediaSource], Bool?)] = [
            ("1-live", status(.active, wants: false, [device(.open)]), [], nil),
            ("2-muted-media", status(.muted, wants: true, [device(.closed)]),
             [source(1, "youtube.com", .brave), source(2, "netflix.com", .chrome)], nil),
            ("3-manual-unmute", status(.active, wants: false, [device(.open)]), [], false),
            ("4-warning", status(.partiallyMuted("AirPods Pro: no mute switch, level 0 may not fully silence"), wants: true,
                                 [device(.levelOnly, capability: .gainOnly, name: "AirPods Pro")]), [source(1, "youtube.com", .safari)], nil),
            ("5-no-mic", status(.unavailable, wants: false, []), [], nil),
        ]
        for (name, mic, sources, override) in scenarios {
            for dark in [false, true] {
                let model = AppModel()
                model.engine.setPreviewState(microphone: mic, sources: sources, sessions: [session], manualOverride: override)
                let view = MenuBarView().environment(model)
                    .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.appearance = host.appearance
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                let file = directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
                try? rep.representation(using: .png, properties: [:])?.write(to: file)
            }
        }
        for dark in [false, true] {
            let model = AppModel()
            let host = NSHostingView(rootView: SettingsView().environment(model).frame(width: 640, height: 560))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 560)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            window.appearance = host.appearance
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("settings-\(dark ? "dark" : "light").png"))
            }
        }
        print("rendered to \(directory.path)")
        exit(0)
    }
}
#endif

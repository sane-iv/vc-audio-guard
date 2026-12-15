#if DEBUG
import AppKit
import SwiftUI
import VCAGCore

/// Debug-only: `VCAudioGuard --render-ui <dir>` renders the main window in several states and
/// every pane (light and dark), plus the menu-bar icons, to PNG files, then exits. The views are
/// the app's real SwiftUI views hosted in AppKit; only the microphone and browser state is staged.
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
                             defaultInputName: devices.first?.name, pendingReconnectUIDs: [], warnings: [], updatedAt: Date())
        }
        func source(_ tab: Int, _ host: String, _ browser: BrowserKind) -> MediaSource {
            MediaSource(key: MediaSourceKey(session: "s", tabId: tab, frameId: 0, mediaId: "e\(tab)"), browser: browser, host: host,
                        muted: false, tabActive: true, lastSeen: Date())
        }
        let sessions = [BrowserSession(id: "s", browser: .brave, connectedAt: Date(), lastMessage: Date()),
                        BrowserSession(id: "t", browser: .chrome, connectedAt: Date(), lastMessage: Date())]
        let scenarios: [(String, Pane, MicrophoneStatus, [MediaSource], Bool?)] = [
            ("overview-live", .overview, status(.active, wants: false, [device(.open)]), [], nil),
            ("overview-muted", .overview, status(.muted, wants: true, [device(.closed)]),
             [source(1, "youtube.com", .brave), source(2, "netflix.com", .chrome)], nil),
            ("overview-manual-unmute", .overview, status(.active, wants: false, [device(.open)]), [], false),
            ("overview-warning", .overview, status(.partiallyMuted("AirPods Pro: no mute switch, level 0 may not fully silence"), wants: true,
                                                    [device(.levelOnly, capability: .gainOnly, name: "AirPods Pro")]),
             [source(1, "youtube.com", .safari)], nil),
            ("overview-no-mic", .overview, status(.unavailable, wants: false, []), [], nil),
            ("general", .general, status(.active, wants: false, [device(.open)]), [], nil),
            ("microphone", .microphone, status(.active, wants: false, [device(.open)]), [], nil),
            ("automation", .automation, status(.active, wants: false, [device(.open)]), [], nil),
            ("browsers", .browsers, status(.active, wants: false, [device(.open)]), [], nil),
            ("diagnostics", .diagnostics, status(.active, wants: false, [device(.open)]), [], nil),
        ]
        for (name, pane, mic, sources, override) in scenarios {
            for dark in [false, true] {
                let model = AppModel()
                model.pane = pane
                model.engine.setPreviewState(microphone: mic, sources: sources, sessions: sources.isEmpty && pane == .overview && name != "overview-live" ? [] : sessions,
                                             manualOverride: override)
                render(MainView().environment(model), size: NSSize(width: 760, height: 560), dark: dark,
                       to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"), settle: 0.6)
            }
        }
        // Menu-bar icons, on light and dark menu-bar backgrounds.
        for dark in [false, true] {
            let tones: [MicrophoneState.Tone] = [.live, .muted, .warning, .unavailable]
            let strip = HStack(spacing: 18) {
                ForEach(tones, id: \.self) { tone in
                    Image(nsImage: StatusItemController.icon(for: tone, pointSize: 28))
                }
            }
            .padding(14)
            .background(Color(nsColor: dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)))
            render(strip, size: nil, dark: dark, to: directory.appendingPathComponent("menubar-icons-\(dark ? "dark" : "light").png"), settle: 0.1)
        }
        print("rendered to \(directory.path)")
        exit(0)
    }

    private static func render(_ view: some View, size: NSSize?, dark: Bool, to file: URL, settle: TimeInterval) {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: size == nil ? [.borderless] : [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentView = host
        window.appearance = host.appearance
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
    }
}
#endif

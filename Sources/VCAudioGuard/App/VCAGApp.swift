import AppKit
import SwiftUI
import VCAGCore

@main
struct VCAGApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel

    init() {
        #if DEBUG
        UISnapshots.runIfRequested()
        #endif
        let model = AppModel()
        _model = State(initialValue: model)
        // The delegate adaptor is created before init returns; hand it the model.
        DispatchQueue.main.async { [delegate] in
            delegate.model = model
            delegate.launchIfReady()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(model)
        } label: {
            MenuBarLabel(state: model.engine.microphone.state, showText: model.settings.showStatusText)
        }
        .menuBarExtraStyle(.window)

        Window("VC Audio Guard Settings", id: "settings") {
            SettingsView()
                .environment(model)
                .frame(minWidth: 620, minHeight: 460)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

/// The menu-bar icon: a colour-coded microphone (not a template image, so the colour shows).
struct MenuBarLabel: View {
    let state: MicrophoneState
    let showText: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: Self.icon(for: state))
            if showText { Text(Self.shortText(for: state)) }
        }
        .accessibilityLabel(state.title)
    }

    static func shortText(for state: MicrophoneState) -> String {
        switch state.tone {
        case .live: "Live"
        case .muted: "Muted"
        case .warning: "Check mic"
        case .unavailable: "No mic"
        }
    }

    static func icon(for state: MicrophoneState) -> NSImage {
        let (symbol, color): (String, NSColor) = switch state.tone {
        case .live: ("mic.fill", .systemGreen)
        case .muted: ("mic.slash.fill", .systemRed)
        case .warning: ("mic.badge.xmark", .systemYellow)
        case .unavailable: ("mic.fill", .systemGray)
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: state.title)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        image.isTemplate = false
        return image
    }
}

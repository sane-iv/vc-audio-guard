import AppKit
import SwiftUI
import VCAGCore

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    private var engine: AutomationEngine { model.engine }
    private var status: MicrophoneStatus { engine.microphone }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            MicrophoneToggle(state: status.state, wantsMute: status.wantsMute,
                             hotKey: model.settings.hotKey?.display) {
                engine.toggleMicrophone()
            }
            .padding(.horizontal, 8)

            VStack(spacing: 2) {
                InfoRow(symbol: "mic", title: "Input", value: inputName)
                InfoRow(symbol: "play.rectangle", title: "Media playing",
                        value: engine.activeSources.isEmpty ? "None" : "\(engine.activeSources.count) source\(engine.activeSources.count == 1 ? "" : "s")")
                if !engine.activeSources.isEmpty {
                    ForEach(engine.activeSources.prefix(3)) { source in
                        Text("\(source.host ?? "page") · \(source.browser.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 34)
                    }
                }
                if model.settings.showVerification { verification }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)

            if let detail = status.state.detail ?? status.warnings.first {
                WarningBanner(text: detail)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            if model.started, model.watchdog != .running, Bundle.main.bundleURL.pathExtension == "app" {
                WarningBanner(text: "Crash protection: \(model.watchdog.label). See Settings › Advanced.")
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            Divider().padding(.horizontal, 12)
            automationSection
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider().padding(.horizontal, 12)

            VStack(spacing: 0) {
                MenuRowButton(title: "Settings…", shortcut: "⌘,") {
                    openWindow(id: "settings")
                    NSApp.activate()
                }
                .keyboardShortcut(",", modifiers: .command)
                MenuRowButton(title: "Quit VC Audio Guard", shortcut: "⌘Q") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            }
            .padding(6)
        }
        .frame(width: 320)
        .animation(.easeOut(duration: 0.18), value: status.state)
        .animation(.easeOut(duration: 0.18), value: engine.activeSources.count)
    }

    private var inputName: String {
        let targeted = status.devices.filter(\.isTargeted)
        switch targeted.count {
        case 0: return status.defaultInputName ?? "None"
        case 1: return targeted[0].name
        default: return "\(targeted.count) microphones"
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("VC Audio Guard")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            if !engine.sessions.isEmpty {
                Label("\(engine.sessions.count)", systemImage: "globe")
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Connected browsers: \(Set(engine.sessions.values.map(\.browser.displayName)).sorted().joined(separator: ", "))")
            }
        }
    }

    /// A ✓ line for each targeted device whose mute is verified. Problems are shown in the warning banner.
    @ViewBuilder
    private var verification: some View {
        ForEach(status.devices.filter { $0.isTargeted && $0.silence == .closed }) { device in
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text("Verified: mute switch on" + (device.capability == .fullControl ? ", input level 0" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)
        }
    }

    private var automationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Automation").font(.system(size: 13))
                    automationSubtitle
                }
                Spacer(minLength: 8)
                Toggle("Automation", isOn: Binding(get: { engine.machine.config.enabled },
                                                   set: { enabled in
                                                       model.settings.automation.enabled = enabled
                                                       engine.setAutomationEnabled(enabled)
                                                   }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            if engine.machine.override != nil {
                Button("Resume automation now") { engine.resumeAutomation() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    @ViewBuilder
    private var automationSubtitle: some View {
        let machine = engine.machine
        if let override = machine.override {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(overrideText(muted: override, endsAt: machine.overrideEndsAt, now: context.date))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            Text(machine.config.enabled ? "Mutes while media plays" : "Paused — nothing happens automatically")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func overrideText(muted: Bool, endsAt: Date?, now: Date) -> String {
        let what = muted ? "Manually muted" : "Manually unmuted"
        guard let endsAt else { return "\(what) until resumed" }
        let remaining = max(0, Int(endsAt.timeIntervalSince(now)))
        return "\(what) · automation resumes in \(remaining / 60):\(String(format: "%02d", remaining % 60))"
    }
}

// MARK: - Components

private struct MicrophoneToggle: View {
    let state: MicrophoneState
    let wantsMute: Bool
    let hotKey: String?
    let action: () -> Void
    @State private var hovering = false

    private var color: Color {
        switch state.tone {
        case .live: .green
        case .muted: .red
        case .warning: .yellow
        case .unavailable: .gray
        }
    }

    private var symbol: String {
        switch state.tone {
        case .live: "mic.fill"
        case .muted: "mic.slash.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .unavailable: "mic.slash"
        }
    }

    private var actionText: String {
        if state.tone == .unavailable { return "Connect a microphone" }
        return wantsMute || state == .muted ? "Click to unmute" : "Click to mute"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(color.opacity(0.16))
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(color)
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.system(size: 14, weight: .semibold))
                    Text(actionText + (hotKey.map { "  \($0)" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.07 : 0.035)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .disabled(state.tone == .unavailable)
        .accessibilityLabel("\(state.title). \(actionText)")
    }
}

private struct InfoRow: View {
    let symbol: String
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }
}

private struct WarningBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.12)))
    }
}

struct MenuRowButton: View {
    let title: String
    var shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.accentColor.opacity(0.85) : .clear))
            .foregroundStyle(hovering ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

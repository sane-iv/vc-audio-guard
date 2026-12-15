import AppKit
import SwiftUI
import VCAGCore

enum Pane: String, CaseIterable, Identifiable, Hashable {
    case overview, general, microphone, automation, browsers, diagnostics
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .general: "General"
        case .microphone: "Microphone"
        case .automation: "Automation"
        case .browsers: "Browsers"
        case .diagnostics: "Diagnostics"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .general: "gearshape"
        case .microphone: "mic"
        case .automation: "wand.and.stars"
        case .browsers: "globe"
        case .diagnostics: "stethoscope"
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.pane }, set: { if let pane = $0 { model.pane = pane } })) {
                row(.overview)
                Section("Settings") {
                    ForEach([Pane.general, .microphone, .automation, .browsers]) { row($0) }
                }
                Section("Support") { row(.diagnostics) }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 196, max: 240)
        } detail: {
            detail
                .navigationTitle(model.pane.title)
        }
        .frame(minWidth: 700, minHeight: 480)
    }

    private func row(_ pane: Pane) -> some View {
        Label(pane.title, systemImage: pane.symbol).tag(pane)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.pane {
        case .overview: OverviewView()
        case .general: GeneralSettingsView()
        case .microphone: MicrophoneSettingsView()
        case .automation: AutomationSettingsView()
        case .browsers: BrowserSettingsView()
        case .diagnostics: DiagnosticsView()
        }
    }
}

// MARK: - Overview

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    private var engine: AutomationEngine { model.engine }
    private var status: MicrophoneStatus { engine.microphone }

    var body: some View {
        Form {
            Section {
                StatusHero(status: status, wouldUnmute: engine.toggleWouldUnmute,
                           hotKey: model.settings.hotKey?.display) { engine.toggleMicrophone() }
            }

            if !problems.isEmpty {
                Section("Needs Attention") {
                    ForEach(problems, id: \.self) { problem in
                        Label {
                            Text(problem).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        }
                    }
                }
            }

            Section {
                LabeledContent("Microphone") {
                    HStack(spacing: 6) {
                        Text(inputName)
                        Button("Change") { model.pane = .microphone }
                            .buttonStyle(.link)
                    }
                }
                LabeledContent("Verification") { verification }
            }

            Section {
                Toggle(isOn: automationBinding) {
                    Text("Mute automatically while media plays")
                    Text(automationSubtitle)
                }
                if let override = engine.machine.override {
                    LabeledContent {
                        Button("Resume Now") { engine.resumeAutomation() }
                    } label: {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(overrideText(muted: override, endsAt: engine.machine.overrideEndsAt, now: context.date))
                        }
                    }
                }
            } header: {
                Text("Automation")
            }

            Section {
                if engine.activeSources.isEmpty {
                    Text(engine.sessions.isEmpty ? "No browser extension connected" : "Nothing playing")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(engine.activeSources) { source in
                        LabeledContent {
                            Text(source.browser.displayName)
                        } label: {
                            Label(source.host ?? "Web page", systemImage: "play.fill")
                        }
                    }
                }
            } header: {
                Text("Playing Media")
            } footer: {
                Text(connectedBrowsers)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !engine.notices.isEmpty {
                Section("Recent Events") {
                    ForEach(Array(engine.notices.enumerated().reversed()), id: \.offset) { _, notice in
                        LabeledContent {
                            Text(notice.date.formatted(date: .omitted, time: .shortened))
                        } label: {
                            Text(notice.text).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .animation(.easeOut(duration: 0.2), value: engine.activeSources.count)
        .animation(.easeOut(duration: 0.2), value: problems)
    }

    private var automationBinding: Binding<Bool> {
        Binding(get: { engine.machine.config.enabled }, set: { enabled in
            model.settings.automation.enabled = enabled
            engine.setAutomationEnabled(enabled)
        })
    }

    private var automationSubtitle: String {
        engine.machine.config.enabled
            ? "Unmutes \(Int(engine.machine.config.unmuteDelay * 1000)) ms after the last media stops."
            : "Paused. The microphone changes only when you click."
    }

    private var inputName: String {
        let targeted = status.devices.filter(\.isTargeted)
        switch targeted.count {
        case 0: return status.defaultInputName ?? "None"
        case 1: return targeted[0].name
        default: return "\(targeted.count) microphones"
        }
    }

    @ViewBuilder
    private var verification: some View {
        let targeted = status.devices.filter(\.isTargeted)
        if targeted.isEmpty {
            Text("No microphone").foregroundStyle(.secondary)
        } else if targeted.allSatisfy({ $0.silence == .closed }) {
            Label(targeted.allSatisfy { $0.capability == .fullControl } ? "Mute switch on, input level 0" : "Mute switch on",
                  systemImage: "checkmark.seal.fill")
                .foregroundStyle(.secondary)
        } else if targeted.allSatisfy({ $0.silence == .open }) {
            Text("Input open").foregroundStyle(.secondary)
        } else {
            Label("Not fully silenced", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        }
    }

    private var connectedBrowsers: String {
        let names = Set(engine.sessions.values.map(\.browser.displayName)).sorted()
        return names.isEmpty ? "Install the browser extension to detect media. See Browsers." : "Connected: \(names.joined(separator: ", "))"
    }

    private var problems: [String] {
        var list: [String] = []
        if let detail = status.state.detail { list.append(detail) }
        list += status.warnings
        if model.started, model.isBundled, model.watchdog != .running {
            list.append("Crash protection: \(model.watchdog.label). Open Diagnostics to reinstall it.")
        }
        if model.hotKeyConflict { list.append("The global shortcut is used by another app. Choose another in General.") }
        return list
    }

    private func overrideText(muted: Bool, endsAt: Date?, now: Date) -> String {
        let what = muted ? "Muted manually" : "Unmuted manually"
        guard let endsAt else { return "\(what) until you resume automation" }
        let remaining = max(0, Int(endsAt.timeIntervalSince(now)))
        return "\(what) · automation resumes in \(remaining / 60):\(String(format: "%02d", remaining % 60))"
    }
}

/// The large microphone state and its single primary action.
struct StatusHero: View {
    let status: MicrophoneStatus
    let wouldUnmute: Bool
    let hotKey: String?
    let toggle: () -> Void

    private var tone: MicrophoneState.Tone { status.state.tone }

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(tone.color.opacity(0.14))
                Image(systemName: tone.symbol)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(tone.color)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 60, height: 60)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(status.state.title)
                    .font(.title2.weight(.semibold))
                    .contentTransition(.opacity)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button(action: toggle) {
                Text(wouldUnmute ? "Unmute" : "Mute")
                    .frame(minWidth: 76)
            }
            .controlSize(.large)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(status.state == .unavailable)
            .accessibilityHint(hotKey.map { "Shortcut \($0)" } ?? "")
        }
        .padding(.vertical, 6)
        .animation(.snappy(duration: 0.25), value: tone)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        let shortcut = hotKey.map { "Click the menu-bar icon or press \($0)" } ?? "Click the menu-bar icon"
        switch tone {
        case .live: return "\(shortcut) to mute."
        case .muted: return "\(shortcut) to unmute."
        case .warning: return "Some input may still be open. Details below."
        case .unavailable: return "Connect or select a microphone."
        }
    }
}

extension MicrophoneState.Tone {
    var color: Color {
        switch self {
        case .live: .green
        case .muted: .red
        case .warning: .yellow
        case .unavailable: .gray
        }
    }
}

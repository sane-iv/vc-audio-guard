import AppKit
import SwiftUI
import VCAGCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView().tabItem { Label("General", systemImage: "gearshape") }
            MicrophoneSettingsView().tabItem { Label("Microphone", systemImage: "mic") }
            AutomationSettingsView().tabItem { Label("Automation", systemImage: "wand.and.stars") }
            BrowserSettingsView().tabItem { Label("Browser", systemImage: "globe") }
            AdvancedSettingsView().tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }
        }
        .scenePadding()
    }
}

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Toggle("Start automation automatically", isOn: $model.settings.startAutomationAutomatically)
                Toggle("Show status text next to the menu-bar icon", isOn: $model.settings.showStatusText)
            }
            Section("Global shortcut") {
                LabeledContent("Toggle microphone") {
                    HStack {
                        Button(recording ? "Press keys…" : (model.settings.hotKey?.display ?? "None")) { startRecording() }
                            .frame(minWidth: 110)
                        if model.settings.hotKey != nil {
                            Button("Clear") { model.settings.hotKey = nil }
                        }
                    }
                }
                if model.hotKeyConflict {
                    Text("That shortcut is already used by another app. Choose a different one.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Notifications") {
                Toggle("Warn when a microphone can't be fully muted", isOn: $model.settings.notifyProblems)
                Toggle("Notify on every automatic mute and unmute", isOn: $model.settings.notifyAutomation)
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: stopRecording)
    }

    private func startRecording() {
        guard !recording else { return }
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stopRecording(); return nil } // Esc cancels
            if let spec = HotKey.spec(from: event) {
                model.settings.hotKey = spec
                stopRecording()
                return nil
            }
            return event
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

struct MicrophoneSettingsView: View {
    @Environment(AppModel.self) private var model

    private enum Mode: String, CaseIterable, Identifiable {
        case defaultInput = "Default input device"
        case all = "All supported input devices"
        case specific = "Specific devices"
        var id: String { rawValue }
    }

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Which microphones") {
                Picker("Mute", selection: Binding(get: { mode }, set: { setMode($0) })) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.radioGroup)
                if mode == .specific {
                    ForEach(model.inventory) { device in
                        Toggle(isOn: Binding(get: { specific.contains(device.uid) },
                                             set: { on in toggle(device.uid, on) })) {
                            deviceLabel(device)
                        }
                    }
                }
                Text("Apps like Discord normally use the default input. Choose “All” if an app records from a specific microphone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mute method") {
                Picker("Method", selection: $model.settings.mutePolicy) {
                    Text("Mute switch + input level 0 (recommended)").tag(MutePolicy.switchAndLevel)
                    Text("Mute switch only, leave input level untouched").tag(MutePolicy.switchOnly)
                }
                .pickerStyle(.radioGroup)
                Text("Original switch states and input levels are always restored when unmuting. Microphones you muted yourself are never unmuted.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Show mute verification in the menu", isOn: $model.settings.showVerification)
            }
            Section("Devices") {
                if model.inventory.isEmpty { Text("No input devices").foregroundStyle(.secondary) }
                ForEach(model.inventory) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        deviceLabel(device)
                        Text(capabilityText(device.capability))
                            .font(.caption)
                            .foregroundStyle(device.capability == .fullControl || device.capability == .switchOnly ? Color.secondary : Color.orange)
                    }
                }
                Button("Refresh") { Task { await model.refreshInventory() } }
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshInventory() }
    }

    private func deviceLabel(_ device: AudioDevice) -> some View {
        HStack {
            Text(device.name)
            if device.isDefaultInput { Text("Default").font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Text(device.transport.rawValue).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func capabilityText(_ capability: MuteCapability) -> String {
        switch capability {
        case .fullControl: "Mute switch and input level — can be verified"
        case .switchOnly: "Mute switch — can be verified"
        case .gainOnly: "Input level only — some microphones still capture at level 0"
        case .unsupported: "No controllable input — VC Audio Guard cannot mute this microphone"
        }
    }

    private var mode: Mode {
        switch model.settings.selection {
        case .defaultInput: .defaultInput
        case .allDevices: .all
        case .specific: .specific
        }
    }

    private var specific: [String] {
        if case .specific(let uids) = model.settings.selection { return uids }
        return []
    }

    private func setMode(_ mode: Mode) {
        switch mode {
        case .defaultInput: model.settings.selection = .defaultInput
        case .all: model.settings.selection = .allDevices
        case .specific:
            model.settings.selection = .specific(model.inventory.filter(\.isDefaultInput).map(\.uid))
        }
    }

    private func toggle(_ uid: String, _ on: Bool) {
        var uids = specific
        if on { if !uids.contains(uid) { uids.append(uid) } } else { uids.removeAll { $0 == uid } }
        model.settings.selection = .specific(uids)
    }
}

struct AutomationSettingsView: View {
    @Environment(AppModel.self) private var model

    private static let overrideChoices: [(String, TimeInterval?)] = [
        ("30 seconds", 30), ("1 minute", 60), ("2 minutes", 120), ("5 minutes", 300), ("15 minutes", 900), ("Until I resume", nil),
    ]

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Rules") {
                Toggle("Mute when media starts", isOn: $model.settings.automation.muteWhenMediaStarts)
                Toggle("Unmute when all media stops", isOn: $model.settings.automation.unmuteWhenMediaStops)
                Toggle("Pause media when I unmute manually", isOn: $model.settings.automation.pauseMediaOnManualUnmute)
                Toggle("Resume that media when I mute manually", isOn: $model.settings.automation.resumeMediaOnManualMute)
            }
            Section("Timing") {
                LabeledContent("Playback detection delay") {
                    Stepper(value: $model.settings.automation.playbackDebounce, in: 0...3, step: 0.1) {
                        Text("\(Int(model.settings.automation.playbackDebounce * 1000)) ms").monospacedDigit()
                    }
                }
                LabeledContent("Unmute delay") {
                    Stepper(value: $model.settings.automation.unmuteDelay, in: 0...10, step: 0.1) {
                        Text("\(Int(model.settings.automation.unmuteDelay * 1000)) ms").monospacedDigit()
                    }
                }
                Text("Short pauses (buffering, skipping) shorter than the unmute delay don't unmute you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Manual override") {
                Picker("A manual mute or unmute lasts", selection: Binding(
                    get: { Self.overrideChoices.firstIndex { $0.1 == model.settings.automation.overrideDuration } ?? 2 },
                    set: { model.settings.automation.overrideDuration = Self.overrideChoices[$0].1 })) {
                    ForEach(Self.overrideChoices.indices, id: \.self) { Text(Self.overrideChoices[$0].0).tag($0) }
                }
                Toggle("End a manual unmute when new media starts", isOn: $model.settings.automation.endUnmuteOverrideOnNewPlayback)
                Button("Resume automation now") { model.engine.resumeAutomation() }
                    .disabled(model.engine.machine.override == nil)
            }
        }
        .formStyle(.grouped)
    }
}

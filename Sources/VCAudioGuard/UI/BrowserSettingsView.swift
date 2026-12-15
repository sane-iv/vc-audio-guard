import AppKit
import SwiftUI
import VCAGCore

struct BrowserSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var newSite = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Browsers") {
                ForEach(BrowserKind.allCases.filter { $0 != .unknown }) { browser in
                    Toggle(isOn: Binding(
                        get: { model.settings.rules.enabledBrowsers.contains(browser) },
                        set: { on in
                            if on { model.settings.rules.enabledBrowsers.insert(browser) }
                            else { model.settings.rules.enabledBrowsers.remove(browser) }
                        })) {
                        HStack {
                            Text(browser.displayName)
                            Spacer()
                            connectionBadge(browser)
                        }
                    }
                }
            }
            Section("Detection") {
                Toggle("Monitor media in all tabs, not only the active tab", isOn: $model.settings.rules.monitorMultipleTabs)
                Toggle("Count muted media as playing", isOn: $model.settings.rules.monitorMutedMedia)
            }

            Section("Websites") {
                ForEach($model.settings.rules.siteRules) { $rule in
                    HStack {
                        Toggle(rule.pattern, isOn: $rule.automate)
                        Spacer()
                        Button(role: .destructive) {
                            model.settings.rules.siteRules.removeAll { $0.pattern == rule.pattern }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Add a website, e.g. coursera.org", text: $newSite)
                        .onSubmit(addSite)
                    Button("Add", action: addSite).disabled(SiteRule.normalize(newSite).isEmpty)
                }
                Toggle("Automate all other websites", isOn: $model.settings.rules.automateOtherSites)
                Text("Turn a website off to exclude it: its media will never mute your microphone.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Extension Setup") {
                Text("Native messaging is configured for: \(model.configuredBrowsers.isEmpty ? "no browsers found" : model.configuredBrowsers.map(\.displayName).joined(separator: ", ")).")
                    .font(.caption)
                Text("Chrome, Brave, Edge, Opera, Vivaldi: open the extensions page, turn on Developer mode, choose “Load unpacked” and select the “chromium” folder.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Firefox: open about:debugging › This Firefox › Load Temporary Add-on and choose “manifest.json” in the “firefox” folder.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Safari: Safari › Settings › Advanced › Show features for web developers, then Develop › Allow Unsigned Extensions, then enable VC Audio Guard in Settings › Extensions.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Show Extensions Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([HelperInstaller.installedExtensions])
                    }
                    Button("Reinstall Browser Support") { model.reinstallHelpers() }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func connectionBadge(_ browser: BrowserKind) -> some View {
        let sessions = model.engine.sessions.values.filter { $0.browser == browser }
        if !sessions.isEmpty {
            Label("Connected", systemImage: "circle.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption)
                .foregroundStyle(.green)
        }
    }

    private func addSite() {
        let pattern = SiteRule.normalize(newSite)
        guard !pattern.isEmpty else { return }
        model.settings.rules.siteRules.removeAll { $0.pattern == pattern }
        model.settings.rules.siteRules.append(SiteRule(pattern: pattern, automate: false))
        newSite = ""
    }
}

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [EventLog.Entry] = []
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section("Crash Protection") {
                LabeledContent("Watchdog", value: model.watchdog.label)
                Text("If VC Audio Guard quits unexpectedly while your microphone is muted, the watchdog restores it. If both the app and the watchdog stop, it can't be restored until one of them runs again.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Reinstall Watchdog") { model.reinstallHelpers() }
                    if model.watchdog == .requiresApproval {
                        Button("Open Login Items") { SMAppServiceOpener.open() }
                    }
                }
            }
            Section {
                LabeledContent("Version", value: model.versionString)
                LabeledContent("Microphone state", value: model.engine.microphone.state.title)
                LabeledContent("Stale mutes repaired this session", value: "\(model.staleRepairs)")
                HStack {
                    Button("Copy Diagnostic Report") { model.copyDiagnosticReport() }
                    Button("Open Logs Folder") { NSWorkspace.shared.open(EventLog.logsDirectory) }
                }
            } footer: {
                Text("The report lists versions, microphones, their controls and recent events. It contains no audio. Nothing is sent anywhere; paste it where you choose.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Input Devices") {
                ForEach(model.inventory) { device in
                    DisclosureGroup("\(device.name) — \(device.capability.rawValue)") {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("UID: \(device.uid)").textSelection(.enabled)
                            Text("Transport: \(device.transport.rawValue) · Channels: \(device.inputChannelCount) · In use: \(device.isRunningSomewhere ? "yes" : "no")")
                            ForEach(device.controls, id: \.address) { control in
                                Text("\(control.address.description): \(control.value.map { String(format: "%.4g", $0) } ?? "unreadable") \(control.writable == true ? "(writable)" : "(read-only)")")
                            }
                        }
                        .font(.system(.caption, design: .monospaced))
                    }
                }
                Button("Refresh Devices") { Task { await model.refreshInventory() } }
            }
            Section("Event Log") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries.reversed()) { entry in
                            Text("\(entry.date.formatted(date: .omitted, time: .standard))  [\(entry.category.rawValue)]  \(entry.message)")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 180)
                Button("Refresh") { entries = model.log.recent }
            }
            Section {
                Button("Reset All Settings…", role: .destructive) { confirmReset = true }
            }
        }
        .formStyle(.grouped)
        .task {
            entries = model.log.recent
            model.refreshWatchdogStatus()
            await model.refreshInventory()
            await model.refreshRepairs()
        }
        .confirmationDialog("Reset all settings to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetSettings() }
        }
    }
}

import ServiceManagement

enum SMAppServiceOpener {
    static func open() { SMAppService.openSystemSettingsLoginItems() }
}

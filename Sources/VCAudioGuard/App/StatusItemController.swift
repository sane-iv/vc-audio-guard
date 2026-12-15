import AppKit
import Observation
import VCAGCore

/// The menu-bar item. Left-click toggles the microphone; right-click (or Control-click)
/// opens the menu. The icon is drawn only from the verified microphone state that
/// `MicrophoneManager` re-reads from Core Audio, never from the requested state.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let item: NSStatusItem
    private let menu = NSMenu()
    private var engine: AutomationEngine { model.engine }

    init(model: AppModel) {
        self.model = model
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        item.autosaveName = "VCAudioGuardStatusItem"
        menu.delegate = self
        menu.autoenablesItems = false
        if let button = item.button {
            button.target = self
            button.action = #selector(buttonPressed(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Show Menu") { [weak self] in self?.showMenu(); return true },
            ])
        }
        observe()
    }

    // MARK: Clicks

    @objc private func buttonPressed(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        if secondary { showMenu() } else { primaryAction() }
    }

    /// Left-click, VoiceOver press and keyboard activation all toggle the microphone.
    private func primaryAction() {
        guard engine.microphone.state != .unavailable else { return showMenu() }
        engine.toggleMicrophone()
    }

    private func showMenu() {
        // Attaching the menu only for this click keeps left-click free for the toggle;
        // the menu is detached again in menuDidClose.
        item.menu = menu
        item.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        item.menu = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    // MARK: Icon

    private func observe() {
        withObservationTracking {
            render()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func render() {
        guard let button = item.button else { return }
        let state = engine.microphone.state
        button.image = Self.icon(for: state.tone)
        button.title = model.settings.showStatusText ? " " + state.shortText : ""
        button.setAccessibilityLabel("VC Audio Guard: \(state.title)")
        button.setAccessibilityHelp(engine.toggleWouldUnmute
            ? "Click to unmute. Right-click for more options."
            : "Click to mute. Right-click for more options.")
        button.toolTip = "\(state.title) — click to \(engine.toggleWouldUnmute ? "unmute" : "mute"), right-click for options"
    }

    static func icon(for tone: MicrophoneState.Tone, pointSize: CGFloat = 14) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tone.nsColor]))
        let image = NSImage(systemSymbolName: tone.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        // Not a template: the colour is the information.
        image.isTemplate = false
        return image
    }

    // MARK: Menu

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = engine.microphone
        let state = status.state

        let header = NSMenuItem(title: state.title, action: nil, keyEquivalent: "")
        header.image = Self.icon(for: state.tone, pointSize: 13)
        header.attributedTitle = NSAttributedString(string: state.title, attributes: [.font: NSFont.menuFont(ofSize: 0).bold])
        header.isEnabled = false
        menu.addItem(header)
        for line in statusLines(status) { menu.addItem(info(line)) }

        menu.addItem(.separator())
        let toggle = NSMenuItem(title: engine.toggleWouldUnmute ? "Unmute Microphone" : "Mute Microphone",
                                action: #selector(toggleMicrophone), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = state != .unavailable
        if let hotKey = model.settings.hotKey { applyShortcut(hotKey, to: toggle) }
        menu.addItem(toggle)

        let automation = NSMenuItem(title: "Automatic Muting", action: #selector(toggleAutomation), keyEquivalent: "")
        automation.target = self
        automation.state = engine.machine.config.enabled ? .on : .off
        menu.addItem(automation)
        if engine.machine.override != nil {
            let resume = NSMenuItem(title: "Resume Automation Now", action: #selector(resumeAutomation), keyEquivalent: "")
            resume.target = self
            resume.indentationLevel = 1
            menu.addItem(resume)
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader("Playing Media"))
        if engine.activeSources.isEmpty {
            menu.addItem(info(engine.sessions.isEmpty ? "No browser connected" : "Nothing playing"))
        } else {
            for source in engine.activeSources.prefix(6) {
                menu.addItem(info("\(source.host ?? "Web page") — \(source.browser.displayName)"))
            }
            if engine.activeSources.count > 6 { menu.addItem(info("and \(engine.activeSources.count - 6) more")) }
        }

        menu.addItem(.separator())
        let microphones = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        microphones.submenu = microphoneMenu(status)
        menu.addItem(microphones)

        menu.addItem(.separator())
        menu.addItem(action("Open VC Audio Guard", #selector(openOverview), key: "o"))
        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        menu.addItem(action("Diagnostics…", #selector(openDiagnostics)))
        menu.addItem(.separator())
        menu.addItem(action("Quit VC Audio Guard", #selector(quit), key: "q"))
    }

    private func statusLines(_ status: MicrophoneStatus) -> [String] {
        var lines: [String] = []
        let targeted = status.devices.filter(\.isTargeted)
        lines.append("Input: " + (targeted.count > 1 ? "\(targeted.count) microphones" : targeted.first?.name ?? status.defaultInputName ?? "None"))
        if !targeted.isEmpty, targeted.allSatisfy({ $0.silence == .closed }) {
            lines.append("Verified: mute switch on" + (targeted.allSatisfy { $0.capability == .fullControl } ? ", input level 0" : ""))
        }
        if let detail = status.state.detail { lines.append(detail) }
        lines += status.warnings
        if model.started, model.watchdog != .running, model.isBundled { lines.append("Crash protection: \(model.watchdog.label)") }
        return lines
    }

    private func microphoneMenu(_ status: MicrophoneStatus) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let selection = model.settings.selection
        let defaultName = status.defaultInputName.map { " (\($0))" } ?? ""
        let defaultItem = action("Default Input\(defaultName)", #selector(selectDefault))
        defaultItem.state = selection == .defaultInput ? .on : .off
        submenu.addItem(defaultItem)
        let allItem = action("All Microphones", #selector(selectAll))
        allItem.state = selection == .allDevices ? .on : .off
        submenu.addItem(allItem)
        if !status.devices.isEmpty {
            submenu.addItem(.separator())
            for device in status.devices {
                let entry = action(device.name, #selector(selectDevice(_:)))
                entry.representedObject = device.uid
                if case .specific(let uids) = selection, uids.contains(device.uid) { entry.state = .on }
                if device.capability == .unsupported { entry.toolTip = "This microphone exposes no control VC Audio Guard can change." }
                submenu.addItem(entry)
            }
        }
        return submenu
    }

    private func info(_ text: String) -> NSMenuItem {
        let entry = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        entry.indentationLevel = 1
        return entry
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        return info(title)
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        entry.target = self
        return entry
    }

    private func applyShortcut(_ spec: HotKeySpec, to entry: NSMenuItem) {
        guard let key = spec.display.last.map({ String($0).lowercased() }) else { return }
        entry.keyEquivalent = key
        var mask: NSEvent.ModifierFlags = []
        if spec.carbonModifiers & 0x1000 != 0 { mask.insert(.control) }
        if spec.carbonModifiers & 0x0800 != 0 { mask.insert(.option) }
        if spec.carbonModifiers & 0x0200 != 0 { mask.insert(.shift) }
        if spec.carbonModifiers & 0x0100 != 0 { mask.insert(.command) }
        entry.keyEquivalentModifierMask = mask
    }

    // MARK: Menu actions

    @objc private func toggleMicrophone() { engine.toggleMicrophone() }
    @objc private func toggleAutomation() {
        let enabled = !engine.machine.config.enabled
        model.settings.automation.enabled = enabled
        engine.setAutomationEnabled(enabled)
    }
    @objc private func resumeAutomation() { engine.resumeAutomation() }
    @objc private func selectDefault() { model.settings.selection = .defaultInput }
    @objc private func selectAll() { model.settings.selection = .allDevices }
    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        model.settings.selection = .specific([uid])
    }
    @objc private func openOverview() { model.showWindow?(.overview) }
    @objc private func openSettings() { model.showWindow?(.general) }
    @objc private func openDiagnostics() { model.showWindow?(.diagnostics) }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Local control (vcagctl app click|menu)

    /// `click` runs the same code path as a left-click; `menu` lists what a right-click shows.
    func handleControl(_ action: ControlAction) -> [String: Any] {
        switch action {
        case .click:
            let before = engine.toggleWouldUnmute ? "unmute" : "mute"
            primaryAction()
            return ["clicked": before]
        case .menu:
            let probe = NSMenu()
            rebuild(probe)
            return ["menu": probe.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.state == .on ? " ✓" : "") }]
        default:
            return [:]
        }
    }
}

extension MicrophoneState.Tone {
    var symbol: String {
        switch self {
        case .live: "mic.fill"
        case .muted: "mic.slash.fill"
        case .warning: "mic.badge.xmark"
        case .unavailable: "mic.slash"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .live: .systemGreen
        case .muted: .systemRed
        case .warning: .systemYellow
        case .unavailable: .systemGray
        }
    }
}

private extension NSFont {
    var bold: NSFont { NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask) }
}

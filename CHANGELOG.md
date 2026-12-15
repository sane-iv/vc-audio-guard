# Release notes

## 1.1.0 (build 2)

### Microphone reliability
- **Fixed: microphone left silent after unmuting.** Apps that use Apple's voice processing (Siri, Safari/WebKit, FaceTime and others) remember the input mute when their session starts and write it back when the session ends. A session that started while VC Audio Guard held the mute re-muted the microphone after VC Audio Guard had restored it, with nothing left to undo it, while the input level looked normal. Reproduced on a MacBook Pro microphone with `vcagctl voice-test --in-process`. VC Audio Guard now follows which apps start capturing during a mute; while one is still capturing it keeps watching the controls it restored, and restores them again if they snap back to muted as that app stops capturing. Verified 3/3 on hardware. A mute not tied to a session ending is left alone (verified 3/3).
- **Fixed: crash protection stopped working after an in-place update.** launchd pinned the old build's signature, so the watchdog could not restart (`EX_CONFIG`). The watchdog is now re-registered whenever the app is moved or updated, and its process is checked every minute.
- An explicit unmute (click, shortcut, menu) now also opens a mute switch that something else left on. Automatic unmuting still never touches a mute VC Audio Guard didn't make.
- `vcagctl app …` replies now report the verified state *after* the action, not before it.
- New diagnostics: `vcagctl voice-test`, `vcagctl level`; in the app, **Diagnostics › Copy Diagnostic Report**.

### New menu-bar interaction
- **Left-click the icon to mute or unmute.** The icon changes only when Core Audio confirms the new state.
- **Right-click (or Control-click)** for the menu: status, input device, verification, playing media, automatic muting, microphone selection, Open VC Audio Guard, Settings, Diagnostics, Quit.
- VoiceOver: pressing the icon toggles; a "Show Menu" action opens the menu.

### Redesigned app window
- One window with a sidebar: **Overview**, **General**, **Microphone**, **Automation**, **Browsers**, **Diagnostics**.
- The Overview shows the microphone state and its single action, the controlled microphone, verification, automation and manual-override countdown, playing media and anything that needs attention.
- Opening the app from Finder or Spotlight while it runs shows the window.

### Installer
- The browser extension now sends only the page's origin (for example `https://www.youtube.com`), never the path or query. Reload the extension in your browser to pick this up.
- Designed disk image with the app, the browser extensions (Chromium archive, Firefox `.xpi`), install guide, troubleshooting, release notes, Native Messaging templates and an uninstaller.

### Compatibility
- Settings from 1.0.0 are kept. Settings loading now tolerates missing or new fields instead of resetting.

## 1.0.0 (build 1)
- First release: Core Audio mute switch + input level control with write-ahead restore records, browser playback automation (Chromium, Firefox, Safari), manual override, global shortcut, site exclusions and a crash-recovery watchdog.

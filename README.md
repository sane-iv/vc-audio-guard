# VC Audio Guard

A native macOS menu-bar utility that mutes your microphone while browser media plays, and puts it back exactly as it was when the media stops. People in Discord, Zoom or any voice app stop hearing your YouTube video through your microphone, and you can still unmute and talk whenever you want.

It works by changing your microphone's **own mute switch and input level** through Core Audio. There is no virtual microphone, no audio routing and no recording: VC Audio Guard never sees your audio.

<p>
  <img src="docs/screenshots/overview-muted-light.png" width="49%" alt="Overview, microphone muted while two tabs play media (light)">
  <img src="docs/screenshots/overview-live-dark.png" width="49%" alt="Overview, microphone live (dark)">
</p>

## Features

- **One click in the menu bar.** Left-click the icon to mute or unmute. Right-click for status and options.
- **Automatic muting.** Mutes when media starts in a browser tab and unmutes 500 ms after the last media stops (configurable). Short pauses don't unmute you.
- **Unmute to talk.** A manual unmute pauses the playing media first, then unmutes, and holds automation off for 2 minutes (configurable). Starting media again ends the hold.
- **Verified state.** Green means the input is open; red means the mute switch is confirmed on (and the input level is 0). If VC Audio Guard can't confirm a full mute, the icon is yellow, never red.
- **Exact restore.** Records the original value of every control before changing it and restores only what it changed. Microphones you muted yourself stay muted.
- **Fail-open.** If the app quits or crashes, it or its watchdog restores the microphone.
- **Voice-session protection.** Repairs the "silent microphone after unmuting" problem caused by apps using Apple's voice processing (such as Safari and FaceTime) writing back an old mute (see [How it works](#how-automatic-microphone-control-works)).
- **Multiple tabs and browsers,** site exclusions, global shortcut (⌃⌥M by default), notifications.
- **Local only.** No network access, no analytics, no audio capture.

## Screenshots

| | |
|---|---|
| ![Menu-bar icon states](docs/screenshots/menubar-icons-light.png) | Menu-bar icon: **green** live · **red** muted and verified · **yellow** needs attention · **grey** no microphone |
| ![Overview with a manual unmute](docs/screenshots/overview-manual-unmute-dark.png) | Manual unmute with the automation countdown |
| ![Overview with a warning](docs/screenshots/overview-warning-light.png) | A microphone without a mute switch: shown as *partially muted*, not as muted |
| ![General settings](docs/screenshots/general-light.png) | General |
| ![Microphone settings](docs/screenshots/microphone-dark.png) | Microphone |
| ![Automation settings](docs/screenshots/automation-light.png) | Automation |
| ![Browser settings](docs/screenshots/browsers-light.png) | Browsers |

Screenshots are rendered from the app's own views (`VCAudioGuard --render-ui <dir>` in a debug build) with staged microphone and browser state.

## Installation

1. Download `VC-Audio-Guard-<version>.dmg` from [Releases](../../releases) and open it.
2. Drag **VC Audio Guard** onto **Applications**, then open it.
3. The build is ad-hoc signed and **not notarised** (no Apple Developer ID was available). The first time, right-click the app › **Open** › **Open**, or use **System Settings › Privacy & Security › Open Anyway**.
4. macOS reports **Background item added**: that is the crash-recovery watchdog. Leave it on.

The disk image also contains the browser extensions, an install guide, troubleshooting, release notes, Native Messaging templates and an uninstaller. Full guide: [docs/INSTALL.md](docs/INSTALL.md).

**Updating:** quit VC Audio Guard (right-click › Quit), then drag the new version into Applications. Settings, website rules and browser setup are kept.

## Browser extension installation

Open VC Audio Guard once first: it copies the extensions to `~/Library/Application Support/VCAudioGuard/Extensions` and connects the browsers.

| Browser | How |
|---|---|
| Chrome, Brave, Edge, Opera, Vivaldi, Arc | Extensions page › **Developer mode** › **Load unpacked** › the `chromium` folder |
| Firefox | `about:debugging` › **This Firefox** › **Load Temporary Add-on** › `firefox/manifest.json` (removed when Firefox quits; no Mozilla-signed build yet) |
| Safari | Built into the app. Safari › Settings › Advanced › *Show features for web developers*; **Develop › Allow Unsigned Extensions**; enable it in Settings › Extensions |

Details: [docs/BROWSER-EXTENSIONS.md](docs/BROWSER-EXTENSIONS.md).

## Native Messaging setup

Nothing to do by hand. On every launch VC Audio Guard writes the Native Messaging manifest (`app.vcaudioguard.host.json`) for each installed Chromium browser and Firefox, pointing at the helper inside the app and allowing only VC Audio Guard's extension ID. **Browsers › Reinstall Browser Support** rewrites them. Locations and templates: [docs/NATIVE-MESSAGING.md](docs/NATIVE-MESSAGING.md).

## Microphone permission

VC Audio Guard **does not need microphone permission**, and doesn't ask for it: it never opens the microphone. Changing a device's mute switch and input level is a Core Audio device setting. Other permissions: the background item (watchdog), optional notifications, and the browser extension's website access, which it uses only to see whether media is playing.

## How automatic microphone control works

1. The browser extension watches `<audio>` and `<video>` elements in each tab and reports *playing* or *paused* with the site's host name. It does not see audio or page content.
2. The app combines reports from all tabs and browsers, applies your website rules, and waits 300 ms so a blip doesn't mute you.
3. To mute, it saves the current values of the microphone's controls to `~/Library/Application Support/VCAudioGuard/mute-state.json` **before** changing anything, then turns the mute switch on and the input level to 0. It reads the values back and shows red only if the switch is confirmed on.
4. When all media has stopped for 500 ms, it restores the saved values, but only for controls still at its mute value. A change you made in the meantime is kept.
5. If another app turns the input back up while muted, VC Audio Guard re-mutes, but stops after 5 attempts in 10 seconds and warns you instead of fighting.
6. **Voice sessions.** Siri, Safari/WebKit, FaceTime and other apps using Apple's voice processing remember the mute switch when their session starts and write it back when it ends. A session that began while you were muted would re-mute the microphone *after* VC Audio Guard restored it, leaving it silent while the level looks normal. VC Audio Guard follows which apps start capturing while you're muted (Core Audio reports this per process). While such an app is still capturing, it keeps watching the controls it restored, and if one snaps back to muted at the moment that app stops capturing, it restores it again.

The measurement behind step 3, on a MacBook Pro microphone: the mute switch alone gave digital silence; input level 0 alone still captured sound (about −48 dBFS). That is why red requires the switch.

## Manual microphone controls

| Control | Action |
|---|---|
| Left-click the menu-bar icon | Mute or unmute. The icon changes only after Core Audio confirms. |
| Right-click or Control-click the icon | Menu: status, input device, verification, playing media, Automatic Muting, microphone selection, Open VC Audio Guard, Settings, Diagnostics, Quit |
| ⌃⌥M (configurable in General) | Mute or unmute from anywhere |
| Overview › Mute/Unmute | Same toggle in the window (Space when the window is focused) |
| VoiceOver | Pressing the icon toggles; the *Show Menu* action opens the menu |
| `vcagctl app mute\|unmute\|toggle\|status` | From Terminal (`/Applications/VC Audio Guard.app/Contents/MacOS/vcagctl`) |

A manual **unmute** also opens a mute switch that another app left on, because you asked for a live microphone. Automatic unmuting never touches a mute VC Audio Guard didn't make.

## Supported browsers

| Browser | Status |
|---|---|
| Brave | Tested end-to-end on macOS (playback detection, multiple tabs, pause on manual unmute) |
| Chrome, Edge, Opera, Vivaldi, Chromium, Arc | Same extension and Native Messaging as Brave; not individually tested |
| Firefox | Supported as a temporary add-on; not tested (Firefox wasn't installed on the test Mac) |
| Safari | Extension builds and registers; enabling it needs *Allow Unsigned Extensions*; not tested in Safari itself |

## Supported macOS versions

macOS 14 Sonoma or later, Apple Silicon. Developed and tested on macOS 27.2.1 (26B131) on a MacBook Pro (Mac16,8). Older supported versions were not tested. Intel Macs are not supported by this build.

## Troubleshooting

See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md). The short version:

- **Yellow icon:** open the window; **Needs Attention** says why. A click unmutes a microphone that something else muted.
- **Nobody hears you but everything says unmuted:** check **Diagnostics › Input Devices** for `muteSwitch = 1`, click the icon, and copy a diagnostic report.
- **Media doesn't mute you:** check **Browsers** shows the browser as connected and the site isn't excluded.
- **Crash-protection warning:** **Diagnostics › Reinstall Watchdog**, or approve it in Login Items.

## Known limitations

- These are **device controls, not a privacy lock**. A microphone (often a Bluetooth headset) may expose no mute switch or no controls at all; VC Audio Guard then shows yellow or grey rather than claiming you're muted. Some drivers may ignore the controls.
- Apps can change the same controls. VC Audio Guard re-mutes a few times, then stops and warns.
- If both the app and its watchdog are stopped while muted, nothing restores the microphone until one runs again (`vcagctl unmute` does it by hand).
- The voice-session repair works while VC Audio Guard is running. If you quit it while a voice session that started during a mute is still open, that session can still write the mute back when it ends; clicking the icon after relaunching fixes it.
- A deliberate mute made within a quarter of a second of a voice session ending could be taken for that session's write-back and undone. Apps that were already capturing when the mute began are not watched, so a write-back from one of them is not repaired automatically (the icon turns yellow and a click fixes it).
- A real Siri request was not tested; the same mechanism was reproduced with a voice-processing capture session.
- Only browser media is detected, not media apps (Spotify app, Music, VLC).
- Not notarised. Firefox needs a Mozilla-signed build for a permanent install; Safari needs *Allow Unsigned Extensions* after each restart and picks up pause requests up to 5 s late.
- USB interfaces and Bluetooth headsets were tested with simulated devices only; the built-in microphone was tested on hardware.

More detail: [TECHNICAL_DESIGN.md](TECHNICAL_DESIGN.md) §5 and §7.

## Uninstallation

Run **Support › Uninstall VC Audio Guard.command** from the disk image. It quits the app (restoring the microphone), removes the watchdog and the browser connection files, moves the app to the Trash, and asks before deleting settings and logs. Remove the extension from each browser yourself. Manual steps: [docs/UNINSTALL.md](docs/UNINSTALL.md).

## Building from source

Requires macOS 14+ on Apple Silicon, Xcode 16 or later (Swift 6) and Node.js (the TypeScript compiler is installed locally by npm).

```sh
swift test                 # unit and integration tests
Scripts/build.sh           # → build/VC Audio Guard.app (Swift, extensions, Safari appex, ad-hoc signed)
Scripts/package.sh         # → dist/VC-Audio-Guard-<version>.dmg (+ .sha256)
```

`package.sh` installs [dmgbuild](https://github.com/dmgbuild/dmgbuild) 2.0.0 (MIT) into `build/.venv-dmg` the first time, to write the disk image's window layout without scripting Finder. `NO_LAYOUT=1` skips it. The version is set in `Scripts/build.sh` (`VERSION`, `BUILD_NUMBER`).

Hardware diagnostics (`vcagctl` inside the app bundle):

```sh
vcagctl list                     # input devices, controls, writability, owned records, capturing apps
vcagctl selftest                 # mute → verify → restore → compare on the default input
vcagctl capture-test             # measures input level open vs muted (needs mic permission for Terminal; nothing stored)
vcagctl level                    # current input level through a plain capture
vcagctl voice-test --in-process  # reproduces the voice-session write-back against the running app
vcagctl unmute                   # restores anything VC Audio Guard changed
```

Layout:

```
Sources/VCAGCore/        Audio/ (Core Audio, mute/restore, state store) · Automation/ · Browser/ · Recovery/ · Support/
Sources/VCAudioGuard/    App/ (AppKit entry, status item, window, helpers) · UI/ (SwiftUI panes)
Sources/VCAGWatchdog/    crash-recovery LaunchAgent
Sources/vcag-nmhost/     Native Messaging host
Sources/SafariExtension/ Safari handler (built into an .appex by Scripts/build-safari.sh)
Sources/vcagctl/         command-line diagnostics
Extensions/              shared TypeScript + per-browser manifests
Scripts/                 build, package, DMG art and docs conversion
docs/                    install, extensions, Native Messaging, troubleshooting, uninstall, screenshots
Tests/                   Audio, Automation, Browser and Recovery tests
```

## Privacy

- VC Audio Guard **does not record, store, analyse or transmit microphone audio**. It never opens the microphone; it changes device settings (mute switch, input level) and reads them back.
- It makes **no network requests** and has no analytics or telemetry.
- The browser extension sends only *playing/paused*, whether the tab is muted or active, and the site's **host name**, and only to the app on this Mac through Native Messaging. Full URLs are reduced to the host before they leave the extension.
- Stored locally: settings (UserDefaults), the restore record (`mute-state.json`, original control values only) and logs of microphone and automation events (`~/Library/Logs/VCAudioGuard`).

## License

No open-source license has been chosen yet; all rights reserved by the author. The microphone technique was studied from [Vorssaint](https://github.com/vorssaint/vorssaint-utils) (GPL-3.0-or-later); no Vorssaint code is included. Its issue #1568 helped identify the voice-session write-back.

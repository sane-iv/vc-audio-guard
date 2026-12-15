# VC Audio Guard — Technical Design

Status: v1.0.0, all milestones implemented (see §7 for what was verified and what wasn't) · Target: macOS 14+, Apple Silicon · Toolchain at time of writing: Xcode 27.2, Swift 6.4.2, macOS 27.2.1

## 1. Goal

Stop media playing through the Mac's speakers from reaching voice-chat participants. Do this by silencing the **microphone at the Core Audio device level** while monitored media plays, then putting the microphone back exactly as it was when playback stops.

Non-goals: virtual microphones, audio routing (BlackHole and similar), inspecting or recording microphone audio, and modifying Discord.

## 2. Reference research: Vorssaint

**Source verified:** `github.com/vorssaint/vorssaint-utils`, the official repository of the `vorssaint` GitHub account. The same account publishes the Homebrew tap. Every other search hit is a fork or an unofficial port. The commit reviewed is `26db70a` (2026-12-14). The implementation is in `Sources/Vorssaint/Services/QuickTools/MicMuteService.swift` (~3,100 lines) and `MicMuteSupport.swift`.

**License: GPL-3.0-or-later.** No Vorssaint code is copied into this project, because copying it would make VC Audio Guard a GPL derivative. Only the *techniques* below are reused, as published engineering knowledge. All code here is an independent implementation.

### What Vorssaint actually does

| Aspect | Vorssaint behaviour |
|---|---|
| Mechanism | Uses only the HAL's AudioObject API: `AudioObjectGet/SetPropertyData`, `AudioObjectIsPropertySettable` and property listeners. No virtual device and no Accessibility API. |
| Devices | Mutes **every** input device, not just the default one, because apps can pick their own input. It skips its own virtual devices. Aggregate devices that have no controls count as covered when all their sub-devices are covered. |
| Controls written | `kAudioDevicePropertyMute` (input scope, master element 0 plus channels 1…N) is set to 1. **Input volume** is also set to 0, through `kAudioHardwareServiceDeviceProperty_VirtualMainVolume` and per-element `kAudioDevicePropertyVolumeScalar`. N comes from `kAudioDevicePropertyStreamConfiguration`, and is never assumed to be less than 2. |
| Why both | Their source comment: *"The mute switch on its own does not zero capture on many Macs, so the volume has to go with it."* Silence is judged by **gain reading 0**. The mute switch only counts as silence when the device has no gain control. |
| Snapshot | Before the first write, every writable control is read and saved, keyed by **device UID** (IDs are reused, UIDs are stable). Re-applying a mute never overwrites the first snapshot. |
| Already muted | A device that is already silent and is *not* recorded as theirs is left alone, so unmuting never opens something the user closed. |
| Verification | Every control is read back after writing. A driver can accept a write and ignore it, or bounce back to a small gain. Their code retries with back-off (0.25, 1, 3, 8 and 20 s) and treats gains below 0.01 as needing a correcting write. |
| Restore order | Master/virtual gain first, then channel scalars, then the mute switch last. Only saved controls are restored. Channel balance is kept. |
| Disconnects | Claims for unplugged devices persist. The device gets its saved level back when it reconnects. |
| Change detection | Listeners on `kAudioHardwarePropertyDevices`, `…DefaultInputDevice`, and the mute and volume controls of each device. These re-apply the wanted state. |
| Threading | All HAL reads and writes run on one serial queue, never the main thread, because HAL calls can block while a device is being reconfigured. |
| Crash recovery | **No external watchdog.** State is checkpointed to `UserDefaults` *before* HAL writes. A clean quit restores the microphone. After a crash, the **next launch** reconciles. Interrupted writes set a "manual check needed" flag. |
| Stated limitation | *"These controls are not a privacy lock: Siri and some voice-processing paths may ignore them, even when the properties read muted."* |

### What we adopt and what differs

- Adopted: the dual mute switch plus zero-gain strategy, snapshots keyed by UID and saved before writing, leaving pre-muted devices alone, read-back verification, restore order, persistent claims across unplugging, and a serial HAL queue.
- Different:
  - The default selection is the **default input device**, as required. "All devices" and "specific devices" are user options.
  - State is kept in a **file shared with an independent watchdog process**, not in `UserDefaults`. This gives fail-open recovery without waiting for the next launch of the app.
  - The design is smaller: no legacy-migration paths and no notch or mixer integration.

## 3. Core Audio microphone controls

The following was observed on this Mac (MacBook Pro Microphone, UID `BuiltInMicrophoneDevice`, 1 channel):

| Control | Selector / scope / element | This Mac |
|---|---|---|
| Hardware/driver mute switch | `kAudioDevicePropertyMute`, input, 0…N (UInt32 0/1) | element 0, **writable** |
| Input volume (scalar) | `kAudioDevicePropertyVolumeScalar`, input, 0…N (Float32 0–1) | element 0 = 0.507, **writable** |
| Input volume (dB) | `kAudioDevicePropertyVolumeDecibels`, input, 0…N | element 0, writable. Read only, never written. |
| Virtual main volume | `kAudioHardwareServiceDeviceProperty_VirtualMainVolume`, input, 0 | 0.507, **writable** (same value as the scalar) |

Supporting properties: `kAudioHardwarePropertyDevices`, `kAudioHardwarePropertyDefaultInputDevice`, `kAudioDevicePropertyDeviceUID`, `kAudioObjectPropertyName`, `kAudioDevicePropertyTransportType`, `kAudioDevicePropertyStreamConfiguration` (input scope), `kAudioDevicePropertyDeviceIsAlive`, `kAudioDevicePropertyDeviceIsRunningSomewhere`. `kAudioHardwarePropertyProcessObjectList` together with `kAudioProcessPropertyIsRunningInput` (macOS 14+) is used for diagnostics only, to show which apps are capturing.

Capability classes. **Every device is classified at runtime; nothing is assumed.**

| Class | Meaning | Status shown |
|---|---|---|
| `fullControl` | writable gain **and** writable mute switch | verified (red) when the switch is on **and** the level is 0 |
| `switchOnly` | writable mute switch, no writable gain | verified (red) when the switch is on |
| `gainOnly` | writable gain, no mute switch | **yellow warning**: level 0 does not silence every microphone (see §7) |
| `unsupported` | nothing writable (common with Bluetooth HFP headsets and some USB mics) | **yellow warning**: cannot mute |

**Measured result that changed the design (§7):** on this Mac, the mute switch alone produced *digital silence*, while input level 0 alone still captured the room at about −48 dBFS. That is the opposite of the assumption in Vorssaint's comment. VC Audio Guard therefore never accepts "level reads 0" alone as proof. Green requires the mute switch to be engaged, plus level 0 wherever a level is writable, unless the user picks *Mute switch only* in Settings.

## 4. Architecture

```
┌────────────── VC Audio Guard.app (menu bar, LSUIElement) ──────────────┐
│ UI (SwiftUI MenuBarExtra, Settings)                                    │
│   ▲ @Observable AppModel                                               │
│ AutomationEngine ── StateMachine ── RuleEvaluator                      │
│   ▲ PlaybackMonitor (media sources)      ▼ desired mute                │
│ BrowserBridge (Unix socket server)     MicrophoneManager (actor, HAL)  │
└──────▲──────────────────────────────────────────▲────────────┬─────────┘
       │ length-prefixed JSON                     │            │ write-ahead
┌──────┴───────────┐                              │      ┌─────▼──────────────┐
│ vcag-nmhost      │◄── stdio Native Messaging ── browser│ mute-state.json     │
│ (one per browser │    extensions (MV3, TS)             │ (App Support, 0600) │
│  connection)     │                                     └─────▲──────────────┘
└──────────────────┘                                           │ reads, restores
                                         ┌─────────────────────┴───────────┐
                                         │ VCAGWatchdog (LaunchAgent via    │
                                         │ SMAppService.agent, KeepAlive)   │
                                         └─────────────────────────────────┘
```

Module boundaries (SwiftPM targets):

| Target | Contents | Depends on |
|---|---|---|
| `VCAGCore` | `Audio/` (HAL abstraction, discovery, mute operations, store, manager), `Automation/`, `Browser/` protocol and validation, `Recovery/` restoration logic | CoreAudio only |
| `vcagctl` | Milestone 1 CLI: list, status, mute, unmute, self-test, capture-test | VCAGCore |
| `VCAudioGuard` (M2) | SwiftUI app, AppKit glue, hotkey, login item | VCAGCore |
| `VCAGWatchdog` (M5) | crash-recovery agent | VCAGCore (`Recovery`, `Audio`) |
| `vcag-nmhost` (M3) | Native Messaging relay | VCAGCore (`Browser`) |
| `Extensions/` (M3, M6) | shared TypeScript plus Chromium, Firefox and Safari wrappers | — |

`Scripts/build.sh` assembles the `.app` bundle from the SwiftPM products: Info.plist, embedded helpers, LaunchAgent plist and an ad-hoc signature. The Safari extension needs an Xcode app-extension target. That project is generated in M6 with `xcrun safari-web-extension-converter`.

### 4.1 Audio layer (Milestone 1)

- `AudioHardware` is a protocol over the HAL, with functions such as `deviceIDs`, `defaultInputDevice`, `read`, `write`, `isSettable` and `hasControl`. `CoreAudioController` is the real implementation. Tests use `FakeAudioHardware`, which simulates drivers that ignore writes, rebound, are read-only, or disconnect.
- `DeviceDiscovery` produces `AudioDevice` values with the UID, name, transport, channel count, default flag and a `ControlSnapshot` for each control address.
- `MuteOperations` is pure, synchronous logic for muting and restoring one device. It is driven by `AudioHardware` and `MuteStateStore`.
- `MuteStateStore` is a JSON file at `~/Library/Application Support/VCAudioGuard/mute-state.json` with mode 0600, written atomically. Each record holds `{uid, name, originals[controlKey: value], phase, ownerPID, updatedAt}`. **Write-ahead:** the record is saved before the first HAL write, so a crash at any point leaves enough to restore.
- `MicrophoneManager` is an `actor` whose executor is a private serial `DispatchSerialQueue`, so HAL calls never block the main thread or the Swift cooperative pool. It owns the listeners, the selection, reconciliation, and the published `MicrophoneState`.

**Mute(device):**
1. Read all controls. If the device is already fully closed and has no record, report `alreadyMuted` and do nothing. If it is partly closed (for example the user set the level to 0 but left the switch off), only the open controls are written and recorded, so the user's own settings are never "restored" open.
2. Plan the writes: every writable mute element that is not already 1, and every writable gain that is not already 0.
3. Merge the originals of the planned controls into the record (existing originals win) and persist it. This is the write-ahead step.
4. Write the mute switch first (silence takes effect immediately), then the gains.
5. Read back. Verified means the mute switch reads engaged and no writable level is open. A gain below 0.01 is corrected once.
6. Drop originals for controls that were never actually changed, so that only controls we changed are ever restored.

**Restore(device):**
1. Load the record. For each saved control, if its current value **still equals our mute target**, write the original back. The order is virtual main gain, then scalar gains, then the mute switch last. If the value differs from our target, someone else changed it after us, so we keep their value and log it.
2. Read back and verify. Remove the record only when every control is confirmed. Controls that still fail stay in the record and are retried on the next event or reconnect.
3. If a device with a record is absent, the record is kept and restored when that UID reappears (reconnect).

**External changes:** a listener event is compared with the last value we wrote. A match is our own echo and is ignored. A mismatch is an *external change*. While the mute is wanted, we re-apply with a limit of 5 re-applies per 10 s; past that we report `partiallyMuted("another app keeps raising the input level")` instead of fighting. While unmuted, we only update the displayed state.

**Default-device change while muted** (selection = default): the new default is muted too, and the old default stays muted until unmute. This is safer, because an app may still hold the old device.

### 4.2 State model

```swift
enum MicrophoneState { case active, muted, partiallyMuted(String), unavailable, error(String) }
```
The shipped enum also has `unsupported(String)`, because the UI must tell "can't be muted" apart from "failed". Per-device evidence is `closed`, `switchOnly`, `levelOnly` or `open`, and per-device outcomes are `muted`, `alreadyMuted`, `levelOnly`, `notSilenced`, `unsupported`, `unavailable` and `failed`. **Green (`muted`) is shown only when every selected device verified silent.** A switch-only device yields `partiallyMuted`.

### 4.3 Automation (Milestone 4)

A state machine over `(sources: Set<MediaSourceID>, override: Override?, automationEnabled)`, which yields a desired state of `.muted` or `.unmuted`:

- `MediaSourceID = browserInstance / tabId / mediaId`. A source counts only if it is playing, audible (unless "monitor muted media" is on) and not on an excluded site.
- Desired state = muted ⇔ automation is on ∧ (no override) ∧ |sources| > 0. A manual override replaces the desired state until it expires (configurable) or until automation is resumed.
- Debounce: a source has to be playing for 300 ms before it counts. Unmute is delayed 500 ms after the last source stops, and is cancelled if anything starts again.
- The engine writes to the microphone only when **desired ≠ last commanded state**, plus event-driven reconciliation and a 60 s safety check. There is no toggling loop.
- Origins are tagged `manual`, `automatic` or `external`. External device changes never change the desired state.
- A manual unmute first sends `PAUSE_ALL` to the extensions, waits for their acknowledgement (up to 300 ms), then restores the microphone.

### 4.4 Browser protocol (Milestone 3)

- Native Messaging uses stdio with a 4-byte little-endian length followed by UTF-8 JSON, maximum 1 MB inbound to the host. Browser messages: `HELLO`, `MEDIA_STATE {tabId, mediaId, state: PLAYING|PAUSED|ENDED|REMOVED, muted, url}`, `TAB_CLOSED`, `HEARTBEAT`. App messages: `PAUSE_ALL`, `RESUME_ALL`, `CONFIG`.
- `vcag-nmhost` is spawned by the browser for each connection. It relays over `~/Library/Application Support/VCAudioGuard/bridge.sock` (mode 0600, same-UID peer check via `getpeereid`). When its stdin closes it sends `BROWSER_DISCONNECTED` itself, so this message comes from the host, not the extension.
- The app validates every message: schema, enums, length limits and integer ranges. The URL is reduced to its host and used only for exclusion matching, never fetched. Sources without a heartbeat for 15 s are expired. All decisions are made in the app.

### 4.5 Recovery (Milestone 5) — fail-open

- `VCAGWatchdog` is a LaunchAgent registered with `SMAppService.agent(plistName:)` and `KeepAlive`. The app registers its PID with it, and the watchdog watches the process with `DispatchSource.makeProcessSource(.exit)`.
- On a clean quit, the app restores the microphone itself and clears its records. On an unexpected exit, the watchdog finds that the records' `ownerPID` is dead and runs the same restore logic: only controls that are still at our target are restored, and devices muted before we intervened have no record. Every step is logged. Absent devices are restored when they reconnect, because the watchdog listens for device-list changes while records remain.
- Second layer: on launch, the app reconciles any leftover records.
- **Limitation:** if the app and the watchdog both die, or the user logs out or power is lost, nothing restores the microphone until one of them runs again. Fail-open is claimed only after the M5 kill tests pass.

### 4.6 Local control

`vcagctl app toggle|mute|unmute|resume|status|quit` sends `HOST_CONTROL` over the same-user socket, for scripts, Stream Deck and testing. Native hosts and the Safari handler drop any extension frame whose type starts with `HOST_`, so web pages can't reach this channel. Any same-user process could already change the microphone directly through Core Audio, so this adds no new capability.

### 4.7 Voice-processing write-back (1.1.0)

**Symptom reported:** after unmuting, nobody could hear the user although VC Audio Guard and Discord both showed the microphone live; nudging the input slider in System Settings fixed it.

**Reproduced (2026-12-15)** with `vcagctl voice-test --scenario stale --in-process` against the running 1.0.0 app, on the built-in microphone:

| t | event | `muteSwitch` | level |
|---|---|---|---|
| 0.03 s | app mutes | 1 | 0 |
| 1.5 s | a voice-processing session (`AVAudioEngine` with `setVoiceProcessingEnabled(true)`) starts; the HAL device list grows 2 → 4 (private aggregates) | 1 | 0 |
| 5.19 s | app unmutes | **0** | 0.5074 |
| 6.67 s | the session stops | **1** | 0.5074 |
| 6.89 s | its aggregate devices disappear (4 → 3 → 2) | 1 | 0.5074 |

A separate process then captured **digital silence**; clearing the switch brought the signal back (−38 dBFS). Repeated 3 of 3 times. The level stays normal, so the input looks healthy while the device streams zeros, which matches the report. Sessions that start *before* the mute snapshot "open" and are harmless (`--scenario inside`, 1 of 1). Discord restarting its capture on device changes did **not** cause a write-back (`--scenario restart`). Vorssaint issue #1568 describes the same voice-processing behaviour, plus a separate Vorssaint bug (an empty restore list treated as "nothing to restore"); VC Audio Guard never claims a restore it did not perform, because state is always re-read from the device.

**Which signal the app can see.** The session's aggregate devices are *private* to the process that created them: the probe (same process) saw the device list grow 2 → 4, but an observer in another process saw 2 throughout. The first 1.1.0 build keyed on device IDs, passed its unit tests and **failed on hardware**. Observed from another process, the session's process starts input (`kAudioProcessPropertyIsRunningInput`) while the mute is held and stops input **in the same 10 ms sample** as the mute is written back.

**Fix** (`MicrophoneManager`, "voice-processing guard"):
- Process objects' running-input state is followed with listeners (`kAudioHardwarePropertyProcessObjectList`, `kAudioProcessPropertyIsRunningInput`).
- When a mute is first wanted, the processes already capturing are the baseline (Discord, Siri's always-on listener). A process outside the baseline that starts input while the mute is held is a *session*.
- On restore, the controls written back are *guarded* while any session is still capturing.
- A guarded control that returns to the mute target is restored again only if a session process stops input within ±0.25 s of the change. Otherwise the mute is treated as deliberate and kept. Guards end 10 s after the last session stops.
- A first, wider window (−0.3/+0.5 s, baseline included) produced **one false repair** on hardware: Vorssaint, which opens input whenever another app does, stopped near a deliberate mute. The window and the baseline exclusion above remove that case in the re-test (§7.1).
- Separately, an explicit **manual** unmute opens a mute switch that VC Audio Guard holds no record for; automatic unmutes never do.

Unit tests: `VoiceSessionGuardTests`. Hardware result: §7.1.

### 4.8 Menu-bar interaction (1.1.0)

`MenuBarExtra` cannot act on a left-click and show a menu on a right-click, so the app uses an AppKit `NSStatusItem` (`StatusItemController`). The button sends its action on `leftMouseUp` and `rightMouseUp`; a right-click or Control-click attaches the `NSMenu` for that click only (`item.menu = menu; button.performClick`) and `menuDidClose` detaches it, so a left-click always reaches the toggle. Keyboard and VoiceOver activation (`performClick` without a mouse event) toggle; an accessibility custom action "Show Menu" opens the menu. The icon is redrawn through Observation from `AutomationEngine.microphone`, which `MicrophoneManager` publishes only after re-reading the device; the requested state never drives the icon. The app entry point is AppKit (`NSApplication`); SwiftUI views are hosted in one `NSWindow` (Overview, settings panes, Diagnostics). `vcagctl app click` runs the same left-click code path and `vcagctl app menu` lists the right-click menu, for testing without Accessibility permission.

## 5. Limitations and risks

1. **These are not privacy locks.** They are driver-level controls. A driver can accept a write and ignore it. Voice-processing capture paths, and per Vorssaint's notes Siri, may bypass the device gain. Mitigation: read-back verification plus the capture test (§6) for each device class. The UI says "muted (verified controls)" and never "guaranteed".
2. **Level 0 alone did not silence the built-in mic here (−48 dBFS), but the switch did.** Other drivers may behave the other way round (Vorssaint reports switch-only failures), so by default both are applied. Microphones without a switch get a yellow warning.
3. **Bluetooth headsets** (HFP/AirPods) often expose no writable input controls, so they are `unsupported` and a warning is shown. A virtual-device fallback would need your explicit approval (requirement 14).
4. **Apps that adjust input gain** (Zoom, Teams, Chrome WebRTC AGC) may raise the gain while we hold it at 0. This is rate-limited and reported. Discord's input sensitivity is in-app and does not use OS gain, so it should not conflict.
5. **Aggregate and multi-output devices** usually have no controls of their own. They are covered only through their sub-devices.
6. **Apps that choose a specific microphone** bypass "default input" mode. "All devices" mode closes this gap.
7. **Media outside browsers** (Spotify, Music, VLC) is not detected in v1. A later option is per-process output detection via `kAudioProcessPropertyIsRunningOutput` (macOS 14, no audio tapping), with an allow-list. Discord itself outputs audio, so it must be excluded.
8. **Device IDs are reused**, so all state is keyed by UID. Two devices with the same UID cannot be told apart and are treated as unresolved.
9. **HAL calls can block** for seconds while devices reconfigure. They run on the serial queue, never on the main thread.
10. **The watchdog cannot cover logout, power loss, or the agent being disabled** in Login Items. The app checks that the watchdog *process* is actually running and shows a banner if it isn't. If launchd restarts the watchdog, a crash of the app during that gap is recovered when the watchdog starts again (`ThrottleInterval` 1 s keeps the gap short).
11. **Unsigned or ad-hoc builds:** `SMAppService` registration and the Safari extension need user approval. Safari needs Develop › Allow Unsigned Extensions until the app is signed with a Developer ID.
12. **Restoring after the user changed the input level while muted:** that value is respected rather than our snapshot. This is intentional.
13. **Firefox:** unsigned extensions can only be loaded as *temporary* add-ons, which are removed when Firefox quits. Permanent installation needs a Mozilla-signed build (AMO). Firefox uses Manifest V2 here to avoid MV3's opt-in host permissions.
14. **Safari:** the extension is embedded in the app, but this is an ad-hoc build, so the user must enable Develop › Allow Unsigned Extensions each Safari session. Safari has no stdio native messaging, so the extension polls through the app-extension handler every 5 s. Commands such as PAUSE_ALL therefore reach Safari on its next poll, up to 5 s later.
15. **Shadow-DOM media without a `play()` call** (pure `autoplay` inside a closed shadow root) isn't seen. Chromium's page-world hook catches `play()` calls on detached and shadow-DOM media. Firefox and Safari see light-DOM media only.
16. **Distribution:** the app is ad-hoc signed and not notarised. Gatekeeper asks the user to approve it on first launch (right-click › Open). A Developer ID signature and notarisation are needed for wider distribution.
17. **Voice-session guard scope:** the repair needs the app running. If the app quits while a session that began during a mute is still open, that session can still write the mute back when it ends (a click on the icon after relaunch opens it). A deliberate mute within ±0.25 s of such a session's process stopping input could be undone. Apps already capturing when the mute began are not guarded, so if one of them uses voice processing and restarts its capture during the mute, its later write-back is not repaired (the icon turns yellow; a click opens it). Siri requests handled inside the always-capturing Siri listener process may fall in that category; a real Siri request was not tested.
18. **Physical clicks** on the status item were not tested by script (no Accessibility permission on the test Mac); `vcagctl app click` exercises the same handler.

## 6. Verification strategy

- **Unit (XCTest):** `FakeAudioHardware` covers mute/restore round trips, pre-muted devices, read-only and ignored writes, rebound gains, disconnects while muted, reconnect restore, external changes, write-ahead persistence and crash-style reload.
- **Hardware (`vcagctl selftest`):** on the real device, snapshot → mute → verify → restore → compare with the snapshot.
- **Capture acceptance (`vcagctl capture-test`):** records from the input for a few seconds each while unmuted and while muted (switch only, gain only, both), computes RMS and peak in dBFS, and **discards the samples**. Nothing is stored. Run it while media plays through the speakers. It needs microphone permission for the terminal.

## 7. Verification record (this Mac, 2026-12-14)

MacBook Pro (Apple Silicon), macOS 27.2.1, built-in microphone (switch + level controls). Discord was capturing from the mic during the tests, so no audible test tones were played.

### Automated tests (1.0.0): `swift test`: 92 tests, 0 failures
Audio (mute/restore, pre-muted devices, refused, ignored and rebounding drivers, write-ahead, disconnect/reconnect, device swap), manager (selection modes, external changes, fight limiter, listener echo, default-device change), state machine (every rule in the spec table, debounce, delays, overrides), protocol validation and framing, playback monitor and site rules, the real Unix-socket bridge, the real `vcag-nmhost` binary (it rejects forged `HOST_HELLO`, and closing the browser ends the session), and recovery.

### Hardware and end-to-end

| Check | Result |
|---|---|
| `vcagctl selftest` | PASS. Verified muted, then restored exactly (0.5074 / 0.5074 / switch 0). |
| **Capture test** (real input level, room noise) | open −42 dBFS RMS · **switch only: digital silence** · **level 0 only: −48 dBFS (still capturing)** · switch + level: **digital silence** · restored: captures again |
| External app raises input to 80 while muted | re-muted within 0.5 s; unmute restored the original 0.5074 |
| `kill -9` with no watchdog | Core Audio kept the mic muted, so a watchdog is required |
| Automation through the running app (simulated browser on the real socket) | mute 300 ms after play; unmute 500 ms after the last stop; 2nd tab keeps the mute; 100 ms blip ignored; tab close and browser disconnect unmute |
| **Real Brave + extension** (local test page, −60 dBFS tone) | 2 tabs, one pauses → still muted; all paused → unmuted; detached `new Audio()` caught by the page-world hook |
| **Manual unmute while media plays** (real Brave) | Brave acknowledged pausing 1 element, then the mic unmuted (2 ms in total) |
| Manual mute / resume automation | as specified (§4.3) |
| Clean quit while muted | the app restored the mic itself before exiting; no record left |
| `kill -9` app while muted (watchdog running) | 13 runs: 11 restored in 0.49–0.74 s, one in 1.17 s, and one in 2.10 s (before the 2 s backstop was added) |
| `kill -9` watchdog, then `kill -9` app | launchd respawned the watchdog and it restored in 0.4 s |
| App killed while the watchdog was restarting | **failed once** with launchd's default 29 s respawn throttle. Fixed with `ThrottleInterval` 1 s (respawn in 45 ms); the scenario then passed 3/3 in about 0.5 s. |
| DMG install | mounted, copied to /Applications, signature valid. The app re-registered the watchdog at the new path and re-pointed the native-messaging manifests. macOS registered the Safari extension (`pluginkit`). |

### Not verified (no hardware, browser or permission available)
- USB microphones, audio interfaces and Bluetooth headsets: covered only by simulated drivers in unit tests.
- Real YouTube: not played aloud because of the live Discord call. YouTube uses a standard light-DOM `<video>`, the same path the Brave test exercised.
- Chrome, Edge, Opera, Vivaldi: not installed or not tested (same extension as Brave). The Opera manifest path is a best guess.
- Firefox: not installed. Safari: the extension builds and registers, but needs Allow Unsigned Extensions, which can't be enabled from a script.
- The global hotkey (the keystroke injection was blocked by a permission prompt; the same code path was tested through `vcagctl app toggle`), notifications, and launch at login.
- The settings window was checked visually through rendered snapshots, not by clicking through it.

## 7.1 Verification record 1.1.0 (this Mac, 2026-12-15)

macOS 27.2.1 (26B131), MacBook Pro (Mac16,8), built-in microphone. Discord, Siri's listener (`corespeechd`) and Vorssaint were capturing throughout. "Signal" means a separate process recorded non-silent input with `vcagctl level` (nothing stored).

### Automated
`swift test`: 99 tests, 0 failures. The real native-host bridge test skips while the app owns the socket, so it was also run with the app quit: passed. TypeScript typecheck clean. Release build with `-warnings-as-errors`: clean.

### Hardware, installed app (`/Applications`, installed from the DMG)

| Check | Result |
|---|---|
| Voice session starts during mute, ends after unmute (1.0.0) | **reproduced 3/3: digital silence**, switch 1, level normal |
| Same with 1.1.0 (final build) | **repaired 3/3**, signal after each; logged as a repaired write-back |
| Deliberate mute right after such a session (guard armed), final build | **kept 3/3** (an earlier build undid it once; see §4.7) |
| Session started before the mute (control) | signal, nothing to repair |
| Left-click code path (`vcagctl app click`) mute / unmute | muted verified (switch 1, level 0) → **digital silence**; unmuted → level 0.5074, switch 0 → signal |
| Right-click menu contents (`vcagctl app menu`) | status, input, Mute, Automatic Muting ✓, Resume, Playing Media, Microphone submenu, Open, Settings…, Diagnostics…, Quit |
| 10 rapid mute/unmute cycles | exact restore (0.5074 / switch 0), no records left |
| Mute switch set by another process, then one click | yellow ("muted outside VC Audio Guard"), click opened it → signal |
| Quit while muted | restored before exit → signal |
| `kill -9` app while muted | watchdog restored in 0.26, 0.26, 0.39 s; no records left; signal |
| Automation through the real `vcag-nmhost` (simulated extension) | muted after the debounce (active at 150 ms, muted at 650 ms), 2nd tab held it, unmuted after the delay (muted at 250 ms, active at 850 ms) |
| Real Brave after the update | reconnected to the new app automatically |
| Update over 1.0.0 | settings byte-identical; extension copies refreshed |
| **Watchdog after in-place update** | **failed first** (launchd `EX_CONFIG`, "needs LWCR update": the registration pinned the old ad-hoc signature). Fixed by re-registering whenever the build identity changes, plus a once-a-minute health check; then respawned after `kickstart -k` |
| DMG | mounts, layout file and background present, app signature valid, arm64, version 1.1.0 (2) |

### Not verified
- **A physical click** on the menu-bar icon, and the icon's appearance in the real menu bar: Accessibility and Screen Recording are not granted to the test shell, so `vcagctl app click` and `app menu` exercised the same handlers. The DMG window layout was not viewed on screen.
- **A real Siri request** (it would listen and speak during a live call). The same mechanism was reproduced with an `AVAudioEngine` voice-processing session. Siri's always-on listener ran throughout.
- **Discord's own input meter**: only that Discord kept capturing, and that a separate recorder got signal.
- Device switching, unplugging and reconnecting: one input device was available. Unit tests only.
- Other browsers, hotkey keystroke, notifications, launch at login (as in §7).

## 8. Milestones (all implemented)

| # | Scope | Exit criteria |
|---|---|---|
| 1 | Core Audio prototype: HAL abstraction, discovery, capability classification, mute/restore, write-ahead store, listeners, `vcagctl`, unit tests | tests green. Built-in mic round-trips exactly. Capture test shows muted ≈ digital silence. |
| 2 | Menu-bar app: `MenuBarExtra`, icon states, toggle, settings persistence, bundle script | app runs without a Dock icon. Toggle mutes and unmutes with verified status. |
| 3 | Chromium extension (TS, MV3), `vcag-nmhost`, socket bridge, protocol validation, multiple tabs | events from 2 tabs appear in the app's diagnostics |
| 4 | Automation: state machine, debounce, overrides, pause-on-unmute, exclusions | rule table from the spec verified with real YouTube playback |
| 5 | Watchdog LaunchAgent, recovery, kill tests | `kill -9` while muted restores the microphone within 2 s. Watchdog kill tests run. |
| 6 | Firefox, Safari, installer for NM manifests | YouTube automation in each browser |
| 7 | Launch at login, hotkey, notifications, error reporting, docs, release packaging | release checklist |

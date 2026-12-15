# VC Audio Guard

A native macOS menu-bar app that mutes your microphone while media plays through your speakers, and restores it exactly as it was when the media stops. People in Discord (or any voice app) then don't hear your YouTube video, and you can still unmute and talk whenever you want.

- It uses your microphone's own **mute switch and input level** through Core Audio. There is no virtual microphone or audio routing.
- Browser extensions (Chrome, Brave, Edge, Opera, Vivaldi, Firefox, Safari) report *playback state only*. The app makes every decision.
- It is **fail-open**. If the app quits or crashes, your microphone is restored, by the app itself or by a small watchdog.
- Everything runs locally. There is no network access, no analytics, and no audio is recorded.

Design, measurements and limitations are in [TECHNICAL_DESIGN.md](TECHNICAL_DESIGN.md).

## Install

Open `dist/VC-Audio-Guard-1.0.0.dmg`, drag the app to Applications, and follow *Read Me First.txt* in the DMG to set up the browser extension. The build is ad-hoc signed and not notarised, so the first launch needs right-click › Open.

## Use

| | |
|---|---|
| Menu-bar icon | green = mic live · red (slashed) = muted and verified · yellow = partly muted or can't verify · grey = no microphone |
| Click the icon | toggle the microphone, see what is playing, pause automation, open Settings |
| ⌃⌥M (configurable) | toggle the microphone from anywhere |
| Manual unmute | pauses the playing media first, then unmutes, and overrides automation for 2 minutes (configurable). Starting media again ends the override. |
| Manual mute | keeps media playing |

## Build from source

Requires macOS 14+ on Apple Silicon, Xcode 16+ (Swift 6) and Node.js (TypeScript compiler, installed locally by npm).

```sh
swift test                 # 92 unit and integration tests
Scripts/build.sh           # → build/VC Audio Guard.app (Swift, extensions, Safari appex, ad-hoc signed)
Scripts/package.sh         # → dist/VC-Audio-Guard-<version>.dmg
```

## Command-line tool

`vcagctl` is inside the app bundle at `Contents/MacOS/vcagctl`.

```sh
vcagctl list                          # input devices, controls, writability, owned records, capturing apps
vcagctl app status|toggle|mute|unmute|resume|quit   # control the running app
vcagctl selftest                      # mute → verify → restore → compare (default input)
vcagctl capture-test [--tone]         # measure the real input level open vs muted (needs mic permission; nothing is stored)
vcagctl unmute                        # restore anything VC Audio Guard changed
```

Don't use `capture-test --tone` while you're in a voice channel, because the tone will be heard there.

## Layout

```
Sources/VCAGCore/      Audio/ (Core Audio, mute/restore, state store) · Automation/ · Browser/ · Recovery/ · Support/
Sources/VCAudioGuard/  menu-bar app (App/, UI/)
Sources/VCAGWatchdog/  crash-recovery LaunchAgent
Sources/vcag-nmhost/   native messaging host
Sources/SafariExtension/  Safari handler (built into an .appex by Scripts/build-safari.sh)
Sources/vcagctl/       CLI
Extensions/            shared TypeScript + per-browser manifests
Tests/                 Audio, Automation, Browser and Recovery tests
```

## Limitations

These are device controls, **not a privacy lock**. Some microphones (often Bluetooth headsets) expose no controls, and some drivers may ignore them. VC Audio Guard verifies what it can and shows yellow instead of claiming you are muted. If both the app and its watchdog are stopped, nothing can restore the microphone until one runs again. See §5 and §7 of the design document.

## Licence note

The microphone technique was studied from Vorssaint (GPL-3.0-or-later). No Vorssaint code is included; this implementation is independent.

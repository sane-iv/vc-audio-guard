# Troubleshooting

Start with **VC Audio Guard › Diagnostics**: it shows the microphone state, every input device and its controls, the watchdog status and recent events. **Copy Diagnostic Report** puts a plain-text summary on the clipboard (no audio, nothing sent anywhere).

## The icon is yellow

VC Audio Guard could not verify a full mute, or something other than VC Audio Guard has muted the microphone. The Overview's **Needs Attention** section says which. Common causes:

- **The microphone has no mute switch** (many Bluetooth headsets). Lowering its level may not fully silence it, so VC Audio Guard won't show red. Use the app you talk in to mute instead.
- **Muted outside VC Audio Guard.** Another app left the microphone's mute switch on. Click the icon (or **Unmute**) and VC Audio Guard opens it, because you asked to unmute. Automatic unmuting never overrides a mute it didn't make.
- **Another app keeps raising the level.** VC Audio Guard stops re-muting after a few attempts to avoid a tug-of-war, and says so.

## Nobody can hear me, but everything shows unmuted

This is the failure 1.1.0 fixes. Siri, Safari, FaceTime and other apps that use Apple's voice processing remember the microphone's mute switch when their session starts and **put it back when the session ends**. If such a session started while VC Audio Guard had you muted and ended after it unmuted you, macOS re-muted the device. The input level still looks normal, which is why nudging the slider in System Settings "fixed" it.

VC Audio Guard 1.1.0 watches for this and restores the microphone again (the Overview lists it under **Recent Events**). If it still happens:

1. Click the menu-bar icon: when the device is muted by something else, the icon is yellow and a click unmutes it.
2. Check **Diagnostics › Input Devices**: `muteSwitch` should be `0` when live.
3. Run `"/Applications/VC Audio Guard.app/Contents/MacOS/vcagctl" list` in Terminal to see the raw controls.
4. Copy a diagnostic report and include it when you report the problem.

## Media doesn't mute me

- **Browsers** shows whether each browser is connected. If it isn't, check the extension is installed and enabled (see *Install the browser extension*), then reload the tab.
- The site may be excluded under **Browsers › Websites**, or **Automate all other websites** may be off.
- Automation may be paused, or you may be in a manual override (the Overview shows a countdown; **Resume Now** ends it).
- Muted tabs don't count unless **Count muted media as playing** is on.
- Click **Reinstall Browser Support** in **Browsers** if you moved the app.

## "Crash protection" warning

The watchdog isn't running. In **Diagnostics**, click **Reinstall Watchdog**. If it says *Needs approval*, open **System Settings › General › Login Items & Extensions** and allow VC Audio Guard.

## The shortcut doesn't work

Another app may use the same combination; **General** shows a warning. Choose a different shortcut.

## My microphone stays muted after a crash

The watchdog restores it within about a second. If the watchdog was also stopped, open VC Audio Guard (it restores on launch) or run:

    "/Applications/VC Audio Guard.app/Contents/MacOS/vcagctl" unmute

## Logs

`~/Library/Logs/VCAudioGuard/events.log` (app) and `watchdog.log` (crash recovery). They contain microphone and automation events, never audio.

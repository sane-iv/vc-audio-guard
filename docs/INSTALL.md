# Installing VC Audio Guard

VC Audio Guard needs macOS 14 Sonoma or later on an Apple Silicon Mac.

## 1. Install the app

1. Drag **VC Audio Guard** onto **Applications**.
2. Open it from Applications. This build is ad-hoc signed and **not notarised**, so the first time macOS may say it cannot verify the developer. Right-click the app, choose **Open**, then **Open** again (or use **System Settings › Privacy & Security › Open Anyway**).
3. A microphone icon appears in the menu bar. VC Audio Guard has no Dock icon unless its window is open.

## 2. Allow crash protection

macOS shows **Background item added**. Leave it on: it is the watchdog that unmutes your microphone if VC Audio Guard ever quits unexpectedly. You can check it in **System Settings › General › Login Items & Extensions**.

## 3. Add the browser extension

The extension tells VC Audio Guard when a tab plays media. VC Audio Guard registers the browser connection (Native Messaging) for every installed browser automatically; you only add the extension. See **Browser Extensions › Install the Browser Extension** in the disk image, or the summary below.

- **Chrome, Brave, Edge, Opera, Vivaldi, Arc:** open the browser's extensions page (for example `chrome://extensions`), turn on **Developer mode**, click **Load unpacked** and choose `~/Library/Application Support/VCAudioGuard/Extensions/chromium`. In VC Audio Guard, **Browsers › Show Extensions Folder** opens it. Don't load it from the disk image: the disk image disappears when it is ejected.
- **Firefox:** open `about:debugging`, choose **This Firefox › Load Temporary Add-on…** and pick `manifest.json` in the `firefox` folder. Firefox removes temporary add-ons when it quits; permanent installation needs a Mozilla-signed build, which this release does not include.
- **Safari:** the Safari extension is inside the app. In Safari, open **Settings › Advanced** and turn on **Show features for web developers**, then choose **Develop › Allow Unsigned Extensions**, then enable **VC Audio Guard** in **Settings › Extensions** and allow it on all websites. Safari forgets the unsigned-extension setting each time it quits.

## Permissions

| What | Why | Asked when |
|---|---|---|
| Background item (watchdog) | Restores the microphone if the app crashes | First launch |
| Notifications (optional) | Warnings when a microphone can't be muted | First launch, only if notifications are on |
| Browser extension access to websites | Detects media playback; it reports only playing/paused and the site's host name | When you add the extension |

VC Audio Guard does **not** need microphone permission: it never records or listens to audio. It changes your microphone's own mute switch and input level through Core Audio.

## Updating

Install the new version over the old one (quit VC Audio Guard first, from its right-click menu). Settings, website rules and the browser connection are kept.

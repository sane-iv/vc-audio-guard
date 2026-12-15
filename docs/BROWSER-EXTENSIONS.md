# Install the browser extension

The extension only reports whether media in a tab is playing, and the site's host name (for example `youtube.com`). It never sees audio, page content or your browsing history, and it talks only to VC Audio Guard on this Mac.

**Open VC Audio Guard once before adding the extension.** On launch it copies the extensions to a permanent folder and registers the browser connection:

    ~/Library/Application Support/VCAudioGuard/Extensions

The archives in this folder are the same extensions, for reference or manual installation.

## Chrome, Brave, Edge, Opera, Vivaldi, Arc

1. Open the extensions page: `chrome://extensions`, `brave://extensions`, `edge://extensions`, `opera://extensions` or `vivaldi://extensions`.
2. Turn on **Developer mode**.
3. Click **Load unpacked** and choose `~/Library/Application Support/VCAudioGuard/Extensions/chromium`.
   (In VC Audio Guard: **Browsers › Show Extensions Folder**. In the file dialog, press ⌘⇧G and paste the path.)
4. Play a video. VC Audio Guard's Overview lists it under **Playing Media**, and **Browsers** shows the browser as connected.

The extension ID is always `pdomcafjepddgnoekidepigffkmckajm`; VC Audio Guard only accepts connections from that ID.

## Firefox

1. Open `about:debugging` › **This Firefox** › **Load Temporary Add-on…**
2. Choose `manifest.json` in `~/Library/Application Support/VCAudioGuard/Extensions/firefox` (or the `.xpi` in this folder).

Firefox removes temporary add-ons when it quits. A permanent install requires a build signed by Mozilla, which this release does not include.

## Safari

The Safari extension is built into the app; there is nothing to copy.

1. Safari › **Settings › Advanced** › turn on **Show features for web developers**.
2. **Develop › Allow Unsigned Extensions** (asks for your password).
3. Safari › **Settings › Extensions** › enable **VC Audio Guard** and allow it on all websites.

Safari forgets **Allow Unsigned Extensions** when it quits, and reports pause requests up to 5 seconds late.

## Removing the extension

Remove it from each browser's extensions page. The uninstaller in **Support** removes VC Audio Guard's browser connection files but cannot remove extensions from browsers.

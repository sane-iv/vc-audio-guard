# Uninstalling VC Audio Guard

## With the uninstaller

Double-click **Support › Uninstall VC Audio Guard.command** in the disk image. If macOS blocks it, right-click it and choose **Open**. It:

1. quits VC Audio Guard, which restores your microphone,
2. restores anything still owed and removes the crash-recovery watchdog,
3. removes the browser connection files (Native Messaging manifests) and the extension copies,
4. moves the app to the Trash,
5. asks before deleting your settings and logs.

It cannot remove the extension from your browsers: do that on each browser's extensions page (and in Safari › Settings › Extensions).

## By hand

1. Right-click the menu-bar icon › **Quit VC Audio Guard** (this restores the microphone).
2. Run `"/Applications/VC Audio Guard.app/Contents/MacOS/VCAudioGuard" --uninstall-helpers`
3. Move **VC Audio Guard** from Applications to the Trash.
4. Optionally delete `~/Library/Application Support/VCAudioGuard`, `~/Library/Logs/VCAudioGuard` and the preferences (`defaults delete app.vcaudioguard.VCAudioGuard`).
5. Remove the browser extensions.

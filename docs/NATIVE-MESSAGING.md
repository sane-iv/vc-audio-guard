# Native Messaging

Browsers talk to VC Audio Guard through a small helper inside the app, `Contents/MacOS/vcag-nmhost`. A browser starts the helper only if a manifest names it and allows the extension's ID.

**VC Audio Guard writes these manifests itself** each time it launches, for every installed browser, so nothing needs doing by hand. **Browsers › Reinstall Browser Support** rewrites them, for example after moving the app.

| Browser | Manifest location (in `~/Library/Application Support/`) |
|---|---|
| Google Chrome | `Google/Chrome/NativeMessagingHosts/app.vcaudioguard.host.json` |
| Chromium | `Chromium/NativeMessagingHosts/…` |
| Brave | `BraveSoftware/Brave-Browser/NativeMessagingHosts/…` |
| Microsoft Edge | `Microsoft Edge/NativeMessagingHosts/…` |
| Vivaldi | `Vivaldi/NativeMessagingHosts/…` |
| Opera | `com.operasoftware.Opera/NativeMessagingHosts/…` |
| Arc | `Arc/User Data/NativeMessagingHosts/…` |
| Firefox | `Mozilla/NativeMessagingHosts/…` |

Safari doesn't use these files: its extension is inside the app.

The templates in this folder show the exact content. Replace `APP_PATH` with the app's location (normally `/Applications/VC Audio Guard.app`).

The helper relays playback reports to the app over a socket in `~/Library/Application Support/VCAudioGuard/` that only your user account can use. It makes no network connections.

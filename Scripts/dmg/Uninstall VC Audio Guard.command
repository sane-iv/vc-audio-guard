#!/bin/bash
# Uninstalls VC Audio Guard: restores the microphone, removes the watchdog and browser
# connection files, moves the app to the Trash, and asks before deleting settings and logs.
set -u
LABEL="app.vcaudioguard"
APP=""
for candidate in "/Applications/VC Audio Guard.app" "$HOME/Applications/VC Audio Guard.app"; do
  [ -d "$candidate" ] && APP="$candidate" && break
done

echo "VC Audio Guard uninstaller"
echo "=========================="
if [ -z "$APP" ]; then
  echo "VC Audio Guard was not found in /Applications or ~/Applications."
  echo "If you moved it, drag it to the Trash yourself after quitting it."
  exit 1
fi
echo "Found: $APP"
read -r -p "Uninstall VC Audio Guard? [y/N] " answer
case "$answer" in [yY]*) ;; *) echo "Cancelled."; exit 0 ;; esac

# 1. Quit the app the normal way, so it restores the microphone itself.
if pgrep -xq VCAudioGuard; then
  echo "Quitting VC Audio Guard (this restores the microphone)…"
  "$APP/Contents/MacOS/vcagctl" app quit >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -xq VCAudioGuard || break; sleep 0.5; done
  if pgrep -xq VCAudioGuard; then
    echo "VC Audio Guard did not quit. Quit it from its menu-bar icon (right-click › Quit) and run this again."
    exit 1
  fi
fi

# 2. Restore anything still owed, remove the watchdog, browser connection files and extension copies.
"$APP/Contents/MacOS/VCAudioGuard" --uninstall-helpers
status=$?
if [ $status -eq 2 ]; then
  echo "Note: a disconnected microphone is still owed a restore. Reconnect it and run"
  echo "      \"$APP/Contents/MacOS/vcagctl\" unmute   before deleting the app, or keep the app until then."
  read -r -p "Continue anyway? [y/N] " answer
  case "$answer" in [yY]*) ;; *) echo "Stopped. Nothing else was removed."; exit 1 ;; esac
fi

# 3. Move the app to the Trash.
mv "$APP" "$HOME/.Trash/VC Audio Guard $(date +%Y%m%d-%H%M%S).app" && echo "Moved the app to the Trash."

# 4. Settings and logs, only with consent.
read -r -p "Also delete settings, website rules and logs? [y/N] " answer
case "$answer" in
  [yY]*)
    rm -rf "$HOME/Library/Application Support/VCAudioGuard" "$HOME/Library/Logs/VCAudioGuard"
    defaults delete "$LABEL.VCAudioGuard" >/dev/null 2>&1 || true
    echo "Deleted settings and logs." ;;
  *) echo "Kept settings and logs (in ~/Library/Application Support/VCAudioGuard and ~/Library/Logs/VCAudioGuard)." ;;
esac

echo
echo "Done. Remove the VC Audio Guard extension from each browser's extensions page"
echo "(and Safari › Settings › Extensions); the uninstaller cannot do that for you."

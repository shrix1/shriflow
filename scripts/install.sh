#!/usr/bin/env bash
# Build → package → install Shriflow into /Applications.
#
#   ./scripts/install.sh              # local-stt build, adhoc signing
#   SIGN_ID="Developer ID..." ./scripts/install.sh   # stable identity (keeps TCC grants)
#
# Notes:
# - The SDK's plist has no usage-description support, so we patch
#   NSMicrophoneUsageDescription in AFTER packaging (a bundled app requesting
#   mic access WITHOUT it is killed by TCC) and re-sign.
# - Ad-hoc signatures change every build → macOS re-prompts the three
#   permissions (Mic / Accessibility / Input Monitoring) after each reinstall.
#   Use a stable SIGN_ID to stop the churn (see tests/platform-qa.md).
set -euo pipefail
cd "$(dirname "$0")/.."

APP=zig-out/dist/Shriflow.app
DEST=/Applications/Shriflow.app

echo "==> build (cloud + local whisper)"
zig build -Dlocal-stt=true

echo "==> package"
rm -rf "$APP"
native package --target macos --signing adhoc --output "$APP"

echo "==> patch Info.plist (mic usage description)"
plutil -insert NSMicrophoneUsageDescription \
  -string "Shriflow records your voice while you hold the dictation key, to transcribe it into text." \
  "$APP/Contents/Info.plist"

echo "==> re-sign (plist edit invalidated the packager's signature)"
if [[ -n "${SIGN_ID:-}" ]]; then
  codesign --force --deep --sign "$SIGN_ID" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep "$APP" && echo "   signature ok"

echo "==> install to $DEST"
rm -rf "$DEST"
ditto "$APP" "$DEST"

echo
echo "Installed. Launch from Spotlight ('Shriflow') or: open $DEST"
echo "First launch re-prompts Mic / Accessibility / Input Monitoring (new signature)."

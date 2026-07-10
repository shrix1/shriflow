#!/usr/bin/env bash
# P4 UI automation smoke: boots the app and asserts the key widgets of every
# surface (onboarding → main → settings sections), then a live dropdown pick
# and the model-manager progress bar, and finally that no dispatch error was
# logged. Run from the repo root in a GUI-capable macOS session.
#
#   ./tests/ui_smoke.sh
#
# Exits non-zero on the first failed assertion.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SNAP=".zig-cache/native-sdk-automation/snapshot.txt"

id_of() { # id_of <role> <name>  -> bare widget id from the current snapshot
  grep -oE "#([0-9]+) role=$1 name=\"$2\"" "$SNAP" | grep -oE '#[0-9]+' | tr -d '#' | head -1
}
refresh() { native automate snapshot >/dev/null; }
click() { native automate widget-click main-canvas "$1" >/dev/null; sleep 0.4; }

echo "==> build (automation)"
zig build -Dautomation=true

echo "==> launch"
./zig-out/bin/shriflow >/tmp/shriflow-smoke.log 2>&1 &
APP_PID=$!
trap 'kill "$APP_PID" 2>/dev/null || true' EXIT
native automate wait

echo "==> onboarding surface (boot route)"
native automate assert 'Welcome to Shriflow' 'Microphone' 'Accessibility' 'Input Monitoring' \
  'Get started' 'role=button name="Open Settings"' 'gpu_nonblank=true'

echo "==> finish onboarding -> main window"
refresh; click "$(id_of button 'Get started')"
native automate assert 'Welcome back, Shri' '18,432' 'total words' 'avg WPM' 'day streak' \
  'Today' 'Yesterday' 'role=button name="Copy transcript"' 'role=button name="Delete transcript"'

echo "==> open settings -> Transcription"
refresh; click "$(id_of button 'Settings')"
native automate assert 'Transcription' 'Formatting' 'Keybinds' 'Behavior' \
  'Transcription mode' 'role=button name="Groq"' 'API keys' 'name="Test"'

echo "==> live dropdown: open provider picker, pick OpenAI"
refresh; click "$(id_of button 'Groq')"
native automate assert 'role=menuitem name="OpenAI"' 'role=menuitem name="Mistral"'
refresh; click "$(id_of menuitem 'OpenAI')"
native automate assert 'role=button name="OpenAI"'
native automate assert --absent 'role=menuitem name="Mistral"'

echo "==> Local mode: model manager progress bar"
refresh; click "$(id_of button 'Local')"
native automate assert 'Model manager' 'role=progress' 'name="Download"' 'Installed' 'Balanced'

echo "==> Behavior + Keybinds sections"
refresh; click "$(id_of button 'Behavior')"
native automate assert 'Realtime dictation' 'Launch at login' 'Save history' 'Clear history'
refresh; click "$(id_of button 'Keybinds')"
native automate assert 'Dictation key' 'Fn / Globe' 'Option Shift V' 'name="Record"'

echo "==> no dispatch errors"
native automate assert --absent 'error event='

echo "PASS: all P4 surfaces verified"

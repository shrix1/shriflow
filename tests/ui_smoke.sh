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

echo "==> launch (hermetic HOME — never touches your real settings/history)"
SMOKE_HOME="$(mktemp -d)"
HOME="$SMOKE_HOME" ./zig-out/bin/shriflow >/tmp/shriflow-smoke.log 2>&1 &
APP_PID=$!
trap 'kill "$APP_PID" 2>/dev/null || true; rm -rf "$SMOKE_HOME"' EXIT
native automate wait

echo "==> onboarding surface (boot route)"
native automate assert 'Welcome to Shriflow' 'Microphone' 'Accessibility' 'Input Monitoring' \
  'Get started' 'role=button name="Open Settings"' 'gpu_nonblank=true'

echo "==> finish onboarding -> main window"
refresh; click "$(id_of button 'Get started')"
# A fresh install is honestly zeroed — no seed stats, no seed history rows.
native automate assert 'Welcome back, Shri' 'total words' 'avg WPM' 'day streak' \
  'No dictations yet'

echo "==> open settings -> Transcription"
refresh; click "$(id_of button 'Settings')"
# The active-summary card names exactly what's selected (Cloud · Groq · <model>).
native automate assert 'Transcription' 'Formatting' 'Keybinds' 'Behavior' \
  'Currently transcribing with' 'Transcription mode' 'role=button name="Groq"' 'API keys' 'name="Test"'

echo "==> live dropdown: open provider picker, pick OpenAI"
refresh; click "$(id_of button 'Groq')"
native automate assert 'role=menuitem name="OpenAI"' 'role=menuitem name="Mistral"'
refresh; click "$(id_of menuitem 'OpenAI')"
native automate assert 'role=button name="OpenAI"'
native automate assert --absent 'role=menuitem name="Mistral"'

echo "==> Local mode: unified on-device model list"
refresh; click "$(id_of button 'Local')"
# One list shows every model, its selection state, and a Download action; the
# default (Balanced) is selected and — nothing installed yet — flags the warning.
native automate assert 'On-device model' 'Quality' 'Balanced' 'Light' \
  '· Selected' 'name="Download"' 'to use Local transcription.'

echo "==> Behavior + Keybinds sections"
refresh; click "$(id_of button 'Behavior')"
# Realtime was removed by request — the app is batch-only now. The recording
# indicator placement (Auto|Notch|Bottom) lives here too.
native automate assert 'Launch at login' 'Save history' 'Clear history' \
  'Recording indicator' 'role=button name="Auto"' 'role=button name="Notch"' 'role=button name="Bottom"' \
  'Dictation sounds' 'role=button name="Off"' 'role=button name="Pop"' 'role=button name="Glass"'
native automate assert --absent 'Realtime dictation'
refresh; click "$(id_of button 'Keybinds')"
native automate assert 'Dictation key' 'Fn / Globe' 'Option Shift V' 'name="Record"'

echo "==> no dispatch errors"
native automate assert --absent 'error event='

echo "PASS: all P4 surfaces verified"

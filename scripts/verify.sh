#!/usr/bin/env bash
# Merge gate for Shriflow. Run after merging each phase branch into main
# (and in CI). Every check must pass before a phase is considered integrated.
#
#   ./scripts/verify.sh            # build + test + native check + automation smoke
#   ./scripts/verify.sh --no-gui   # skip the automation smoke (headless/CI without a window server)
#   LOCAL_STT=1 ./scripts/verify.sh  # also build with -Dlocal-stt=true (once P2b lands)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

fail=0
step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
check() { if "$@"; then printf '   \033[32mok\033[0m: %s\n' "$*"; else printf '   \033[31mFAIL\033[0m: %s\n' "$*"; fail=1; fi; }

step "zig build (cloud-only)"
check zig build

if [[ "${LOCAL_STT:-0}" == "1" ]]; then
  step "zig build -Dlocal-stt=true"
  check zig build -Dlocal-stt=true
fi

step "zig build test"
check zig build test

step "native check (markup + model-contract + manifest)"
check native check

step "native validate app.zon"
check native validate app.zon

if [[ "${1:-}" != "--no-gui" ]]; then
  step "automation smoke"
  if zig build -Dautomation=true >/dev/null 2>&1; then
    # Hermetic HOME: the app now persists settings/history under
    # ~/Library/Application Support/Shriflow — a smoke must neither read nor
    # clobber the user's real data (and must always boot onto onboarding).
    smoke_home="$(mktemp -d)"
    HOME="$smoke_home" ./zig-out/bin/shriflow >/dev/null 2>&1 &
    app_pid=$!
    sleep 4  # let the app boot + write its first automation snapshot
    native automate wait >/dev/null 2>&1 || true
    # Read the snapshot file directly rather than `native automate assert`: the
    # 15ms drain timer rebuilds the view ~66x/s and assert's poll races that
    # rewrite (P5 makes the drain event-driven). A fresh install boots into
    # onboarding; assert its heading + zero dispatch errors + the app is alive.
    snap=.zig-cache/native-sdk-automation/snapshot.txt
    if kill -0 "$app_pid" 2>/dev/null \
       && grep -q 'Welcome to Shriflow' "$snap" 2>/dev/null \
       && grep -q 'dispatch_errors=0' "$snap" 2>/dev/null; then
      printf '   \033[32mok\033[0m: automation smoke\n'
    else
      printf '   \033[31mFAIL\033[0m: automation smoke\n'; fail=1
    fi
    kill "$app_pid" >/dev/null 2>&1
    wait "$app_pid" 2>/dev/null
    rm -rf "$smoke_home"
  else
    printf '   \033[31mFAIL\033[0m: automation build\n'; fail=1
  fi
fi

echo
if [[ $fail -eq 0 ]]; then printf '\033[32mVERIFY OK\033[0m\n'; else printf '\033[31mVERIFY FAILED\033[0m\n'; fi
exit $fail

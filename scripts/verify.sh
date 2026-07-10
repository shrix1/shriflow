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
    ./zig-out/bin/shriflow >/dev/null 2>&1 &
    app_pid=$!
    sleep 3  # let the app bring up its automation server before we poll it
    # Assert the main view rendered with no dispatch errors.
    # A fresh install boots into onboarding (onboarding_done defaults false);
    # assert the onboarding heading, which is the real default-boot surface.
    if native automate wait >/dev/null 2>&1 \
       && native automate assert 'Welcome to Shriflow' --timeout-ms 15000 >/dev/null 2>&1 \
       && native automate assert --absent 'error event=' >/dev/null 2>&1; then
      printf '   \033[32mok\033[0m: automation smoke\n'
    else
      printf '   \033[31mFAIL\033[0m: automation smoke\n'; fail=1
    fi
    kill "$app_pid" >/dev/null 2>&1
    wait "$app_pid" 2>/dev/null
  else
    printf '   \033[31mFAIL\033[0m: automation build\n'; fail=1
  fi
fi

echo
if [[ $fail -eq 0 ]]; then printf '\033[32mVERIFY OK\033[0m\n'; else printf '\033[31mVERIFY FAILED\033[0m\n'; fi
exit $fail

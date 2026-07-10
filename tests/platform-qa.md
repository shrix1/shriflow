# P1 Platform — QA checklist

Much of P1 is macOS system integration that **cannot be verified headlessly**:
it needs a real Mac with TCC grants, a microphone, a live event tap, and eyes on
the HUD. This file lists (a) what `zig build test` already proves, and (b) the
manual checklist a human runs on the machine. Everything here builds clean and
`zig build` + `zig build test` + `native check` are green.

The HUD is a real non-activating `NSPanel` drawn by the shim (Path B — see
panel.zig header + PLAN.md decision log). Consequence: it is **not** captured by
`native automate screenshot` (which only sees SDK `gpu_surface` views), so HUD
visuals and focus-steal are manual-only.

---

## Automated (green now) — pure logic, `zig build test`

| Area | File | Tests |
|---|---|---|
| Hold-vs-tap threshold, chord match (exact modifiers), Fn detection, capture→Binding, mods mapping | `hotkeys.zig` | 4 |
| f32→i16 clamp, sliding RMS level meter, PCM ring roundtrip, RMS bounds | `mic.zig` | 4 |
| Focus classify (editable/secure/settable roles), terminal typing preference | `focus.zig` | 4 |
| Inject guard (secure/no-target/editable), method precedence, paste-last replay, remember | `inject.zig` | 6 |
| Perm mappings (AV status, IOHID access), Settings deep-link URLs | `permissions.zig` | 3 |
| HUD placement math: pickScreen (containment + nearest + empty), bottom-center origin (multi-display), card stacking | `panel.zig` | 5 |
| Bridge: FIFO roundtrip, partial-drain order, overflow drops oldest audio_level (never hotkey), audio can't displace a critical ring, **concurrent post/drain accounting**, hudVisible | `module.zig` | 7 |
| CGEventMask bit packing | `mac.zig` | 1 |
| Harness covers every PlatformCmd variant (comptime) | `harness.zig` | 1 |

Run: `zig build test` (whole suite 85/85), `native check`, `zig build`.

---

## Prerequisites on the Mac

1. **Sign with a STABLE identity** (`native package --signing identity …` or a
   fixed adhoc cert). Re-signing resets TCC grants — an unstable identity makes
   every run re-prompt. (PLAN.md §1.)
2. Grant in System Settings → Privacy & Security:
   - **Microphone** (mic capture)
   - **Accessibility** (AX focus probe + text injection + event tap)
   - **Input Monitoring** (CGEventTap key capture)
3. If the Globe key still switches input source, set Keyboard → "Press 🌐 key
   to" = **Do Nothing** (documented peer-app workaround; we consume the Fn
   event, but some macOS versions still act on it).

Drive all commands quickly with the dev harness:
`platform.harness.run(&platform)` (skips `quit_app`) — logs each command and the
drained Bridge events.

---

## Manual checklist (PLAN.md §3-P1 acceptance)

### Permissions / onboarding
- [ ] Fresh machine: `check_permissions` reports the true state of each of the
      three; `request_permission` prompts and the grant posts a `.permission`.
- [ ] `open_settings_pane` opens the correct Privacy pane per kind.

### Hotkeys (event tap)
- [ ] **Fn hold** → `.hotkey{.down}` on press, `.hotkey{.up}` on release after
      ≥ 300 ms.
- [ ] **Fn tap** (< 300 ms) → `.hotkey{.down}` then `.hotkey{.tap}`.
- [ ] **Esc while active** (after a `hud` show / `start_mic`) → `.hotkey{.cancel}`
      and Esc is consumed (does not reach the app).
- [ ] Fn press does **not** trigger the system Globe/emoji switcher (consumed).
- [ ] Chord binding (e.g. ⌥Space): fires only on the exact chord, not supersets.
- [ ] **paste-last** binding (⌥⇧V) → `.hotkey{.paste_last}`.
- [ ] Settings recorder: `capture_next_binding`, press a chord → `.binding_captured`
      with the right key+mods; Fn alone → `{.kind = .fn_key}`.
- [ ] Leave the app idle long enough for `kCGEventTapDisabledByTimeout`; confirm
      the tap auto-re-enables (hotkeys keep working).

### Mic
- [ ] Recording starts **< 50 ms** after key-down — log `budget_record_start_ms`:
      the first `.audio_chunk`/`.audio_level` `at_ms` minus the `.hotkey{.down}`
      `at_ms`. (Pre-warm is the whole point.)
- [ ] `.audio_level` arrives ~30 Hz; the HUD waveform moves with your voice.
- [ ] `.audio_chunk` samples are 16 kHz mono i16 and reconstruct clean audio.
- [ ] Unplug / switch the default input mid-recording → capture continues on the
      new device (hot-swap), no crash.

### Injection (re-probe → route)
- [ ] Paste lands at the caret in **TextEdit, Chrome, Safari, Slack, Notes,
      Mail, VS Code**.
- [ ] **Terminal / iTerm** inject via typing (`type_unicode`), not paste.
- [ ] **Password / secure field** → `.inject_done{.secure_field}`, nothing typed.
- [ ] **No focused editable field** → `.inject_done{.no_target}` (session shows
      the card; text already on the clipboard).
- [ ] Clipboard is restored **byte-identical** ~300 ms after a paste-restore
      inject (copy something first, dictate, confirm the original returns —
      including non-text types).
- [ ] `paste_last` re-injects the previous transcript.

### HUD (Path B — focus-steal is the #1 risk)
- [ ] Pill appears **bottom-center of the screen owning the frontmost window**;
      correct on a second display and after moving the frontmost window across
      displays.
- [ ] Pill is visible **over a full-screen app** (Space).
- [ ] **While the pill shows, typing in Chrome keeps going** — the HUD NEVER
      becomes key/main and never steals focus (the core Path-B guarantee).
- [ ] States render: recording (✕ | waveform | ✓), processing (spinner),
      success (✓ flash, auto-hide ~600 ms), error (⚠ + message, auto-hide
      ~2.5 s), and the fallback **card** (hint + transcript + Copy + ✕).
- [ ] Clicking ✕ → `.panel{.cancel_pressed}`, ✓ → `.confirm_pressed`,
      card Copy → `.copy_pressed`, card ✕ → `.card_dismissed`.
- [ ] Clicking the transparent area around the pill passes through to the app
      below (hit-testing only claims the drawn controls).

### Lifecycle
- [ ] `set_accessory_mode(true)` hides the Dock icon; `(false)` shows it.
- [ ] `quit_app` terminates cleanly (event-tap thread + mic torn down).

---

## Known caveats to watch
- **Fn suppression** varies by macOS version — the Keyboard "Do Nothing"
  workaround is the fallback; also offer the ⌥Space preset in onboarding.
- **AUHAL client format**: we request 16 kHz mono float32 and let AUHAL
  convert. If an exotic device rejects it, capture falls silent — check the
  device's native format and add a fallback ASBD if seen in the field.
- **Clipboard restore race**: a user copy within the 300 ms restore window can
  be clobbered by the restore; acceptable for v1, revisit if reported.

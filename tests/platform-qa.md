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
| HUD placement math: pickScreen (containment + nearest + empty), bottom-center origin (multi-display), card stacking; **notch geometry** (hasNotch aux-guards, notchRect standard formula, notchLayout top-flush/centered/two coordinate spaces, resolveMode full auto/notch/bottom matrix); **wave math** (waveGain monotonic/clamped/silence→0, barHeight endpoints, barX fit/uniform-gap/symmetry) | `panel.zig` | 13 |
| Bridge: FIFO roundtrip, partial-drain order, overflow drops oldest audio_level (never hotkey), audio can't displace a critical ring, **concurrent post/drain accounting**, hudVisible | `module.zig` | 7 |
| CGEventMask bit packing | `mac.zig` | 1 |
| Harness covers every PlatformCmd variant (comptime) | `harness.zig` | 1 |

Run: `zig build test` (whole suite green), `native check`, `zig build`.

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

### HUD (Path B — notch overlay + bottom pill; focus-steal is the #1 risk)
The HUD now has TWO layouts behind one HudState contract, chosen per show by
**Settings → Behavior → Recording indicator** (Auto | Notch | Bottom):
- **Notch overlay** (Auto on a notched built-in, or forced Notch): pure-black
  wings extending the physical camera housing, a small 5-bar equalizer in the
  LEFT wing, spinner/✓ there too; the fallback card / error message expands as
  a black dropdown BELOW the notch. No chips — Esc cancels, release confirms.
- **Bottom pill** (Bottom, or Auto with the frontmost window on a non-notch
  screen): the dark 130×28 capsule with a **subtle gray ✕ circle** (20 pt),
  **a dense 16-bar smoothed wave**, and a **solid white ✓ circle**.
Both are invisible to `native automate`, so verify by eye. Levels come from
the live `audio_level` (RMS @ ~30 Hz).

**Notch overlay — look (placement=Auto or Notch, on the MacBook display)**
- [ ] While recording, the shape reads as ONE seamless black slab with the
      housing: true #000 (no gray mismatch), NO shadow halo, square top
      corners flush with the screen edge, ~14 pt bottom corners.
- [ ] A small 5-bar equalizer ripples with speech in the LEFT wing (travelling
      bump, eases down on pause); the right wing stays empty.
- [ ] Release → a small spinner in the wing → text pastes → brief ✓ → the
      overlay collapses/hides (~600 ms).
- [ ] No editable target → a black dropdown expands below the notch (one
      merged shape, ~18 pt bottom corners): hint + transcript + **Copy**
      (`.copy_pressed`) + ✕ (`.card_dismissed` — the panel actually closes).
- [ ] Error → dropdown with red ⚠ + white message, auto-hides ~2.5 s.
- [ ] Clicks anywhere on the closed black shape pass through to the app below;
      typing in Chrome keeps working while it shows (never key/main, level 27).
- [ ] Menu-bar extras/status items are never blocked (the panel is only
      notch + 44 pt wings wide).
- [ ] Placement matrix: Auto + frontmost on the built-in → notch; Auto +
      frontmost on an external display → bottom pill on THAT screen; Notch +
      frontmost external → overlay stays on the built-in and the paste still
      lands in the external app; Bottom → always the pill.
- [ ] Changing the Behavior toggle mid-recording re-anchors the HUD live.
- [ ] Overlay visible over a fullscreen Space; unplugging the display
      mid-recording falls back (debounced re-anchor) without a crash.

**Bottom pill (placement=Bottom; full regression sweep of the original HUD)**
- [ ] Pill is a clean **capsule** — a mini 130×28 rounded rectangle with true
      semicircular ends and flat top/bottom, **never a stretched oval / "rugby
      ball"** (regression: passing the 999 sentinel to both x/y radii made AppKit
      clamp to width/2 × height/2 → an ellipse; the radius is now clamped to
      height/2 for both axes).
- [ ] ✕ sits in a subtle gray circle on the left and ✓ in a solid white circle
      on the right, each ~20 pt.
- [ ] The center is a **dense 16-bar smoothed wave** (2 pt bars, 1-2-1
      neighbor smoothing) reading as ONE organic Wispr-style wave — never
      discrete equalizer poles, sparse lines, or dots.
- [ ] At silence the bars rest as a row of small **2×3 nubs** (a flat idle
      floor) — neither a dead-flat line nor fully collapsed.

**Wave responsiveness**
- [ ] Speaking makes the wave **flow** left→right and swell with your voice;
      louder speech pushes it toward full height (~16 pt) and it eases back
      down smoothly on a pause — no lock-step flicker, stutter, or glitch.
- [ ] A short loud syllable produces a smooth travelling swell, not an
      isolated single-bar spike (smoothing spreads it into neighbors).

**Dismissal / animation**
- [ ] Clicking **Copy** on the fallback card dismisses it — the panel fades
      out (~180 ms ease-in); ✕ and every auto-hide use the same fade.
- [ ] Starting a new dictation DURING a fade brings the HUD back instantly at
      full opacity (no half-faded ghost, no vanishing mid-recording).

**Chips / interaction (20 pt targets)**
- [ ] Clicking the ✕ circle → `.panel{.cancel_pressed}`; clicking the ✓ circle →
      `.panel{.confirm_pressed}`. The 20 pt chips remain usable click targets.
- [ ] Clicking the transparent area around the pill (and the gaps between bars)
      passes through to the app below — hit-testing only claims the two chips.

**Placement / focus (unchanged Path-B guarantees)**
- [ ] With placement=Bottom (or Auto + a non-notch frontmost screen) the pill
      appears **bottom-center of the screen owning the frontmost window**;
      correct on a second display and after moving the frontmost window across
      displays.
- [ ] Pill is visible **over a full-screen app** (Space).
- [ ] **While the pill shows, typing in Chrome keeps going** — the HUD never
      becomes key/main and never steals focus (the core Path-B guarantee).

**Other states**
- [ ] Processing: a centered spinner (radius 10) rotates smoothly; the ✕ chip
      stays on the left.
- [ ] Success: a ✓ flashes and the pill auto-hides after ~600 ms.
- [ ] Error: ⚠ + message on the red pill, auto-hides after ~2.5 s.
- [ ] Fallback **card** (hint + transcript + Copy + ✕) stands **alone** at the
      bottom — there is **no empty pill/oval drawn behind or below it**.
- [ ] Card Copy → `.copy_pressed`. Card ✕ → `.card_dismissed` and **the panel
      actually closes** (orders out) — regression: the handler set state to idle
      but never issued `.hud = .hidden`, so the ✕ appeared dead.

### Sound feedback (audible only — no automation)
Settings → Behavior → "Dictation sounds" (Off | Pop | Tink | Glass; default
Pop). Each theme = a start blip + a softer stop blip (macOS system sounds at
30% volume via NSSound: Pop→Bottle, Tink→Blow, Glass→Purr).
- [ ] Start of recording plays the theme's start blip; key-release plays the
      stop blip IMMEDIATELY (not after the 90 ms tail-grace).
- [ ] Esc mid-recording plays the stop blip once; Esc while idle is silent;
      cancelling during the grace window does NOT double-blip.
- [ ] Picking a theme in Settings previews its start sound; Off previews
      nothing and silences both ends.
- [ ] Subtlety check: blips are clearly quieter than system alerts and don't
      audibly bleed into the transcription.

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
- **Packaging (notch overlay)**: the emitted Info.plist must NOT set
  `NSPrefersDisplaySafeAreaCompatibilityMode` (absence is correct) — that key
  shrinks the screen away from the notch, the opposite of what the overlay
  needs. Dev `zig build run` has no plist → fine.
- **Keychain + ad-hoc signing**: each rebuild changes the code signature, so
  macOS may re-prompt for access to the saved API-key items until dev builds
  are signed with a stable identity (same churn as the TCC grants above).

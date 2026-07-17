# Shriflow — first run on your Mac

The app is feature-complete but the last mile (real hotkey/mic/injection, the
three TCC permissions, and a cloud API key) can only be exercised on your
machine. This is the checklist to get from a fresh checkout to **M1** — hold a
key, speak, and watch cleaned-up text paste into whatever you're typing in.

## 0. Prereqs (one-time)
- **Zig 0.16** (`brew install zig`) and **Xcode** command-line tools.
- **Native SDK CLI 0.4.1**: `npm i -g @native-sdk/cli`. The repo expects it at
  the committed symlink `vendor/native-sdk-cli`; recreate it if broken:
  `ln -sfn "$(npm root -g)/@native-sdk/cli" vendor/native-sdk-cli`
- Two keys (both free tiers) — the pipeline is **transcription → cleanup**:
  - **Transcription (STT):** a **Groq API key** (console.groq.com) for the
    default cloud Whisper — *or* skip it and use an on-device model
    (Settings → Transcription → Local).
  - **Cleanup (LLM):** a **Vercel AI Gateway key** (vercel.com dashboard → AI
    Gateway) — the default cleanup runs the fast open model `openai/gpt-oss-20b`
    through the Gateway. To use ONE key instead, switch Settings → Formatting →
    provider to **Groq** (reuses your Groq STT key).

## 1. Build & run
```bash
zig build            # cloud-only (fast). add -Dlocal-stt=true for whisper.cpp
zig build run        # launches the app; it opens on the onboarding screen
```
On first launch the app is a **normal windowed app** (not yet menu-bar-only)
so you can reach the window and Settings while granting permissions.

## 2. Grant the three permissions (onboarding walks you through it)
The onboarding screen has a step + "Open Settings" button for each. Grant all
three in **System Settings → Privacy & Security**:
1. **Microphone** — to capture your voice.
2. **Accessibility** — to insert text into other apps (and for the event tap).
3. **Input Monitoring** — for the global hotkey (the event tap).

> ⚠️ **Dev-build caveat:** an ad-hoc-signed binary's TCC grants are tied to its
> code signature, so a plain `zig build` rebuild can *reset* these grants and
> make you re-approve. Running a dev build and an installed copy that share the
> bundle id has the same effect. To avoid the churn, sign dev builds with a
> **stable self-signed identity** (or a real Developer ID once you have one) —
> see `tests/platform-qa.md`. If the hotkey or paste silently stops working
> after a rebuild, re-check these three toggles first — the app now also shows
> a **"Dictation is off — macOS revoked its permissions"** banner on the main
> window (and in Settings → Keybinds) whenever this happens, with a
> **Fix permissions** button that reopens the setup flow.

## 3. Add your keys
Settings → Transcription: paste your Groq key (or pick Local + download a
model). Settings → Formatting: paste your Vercel AI Gateway key (default
cleanup = openai/gpt-oss-20b), or switch the provider to Groq for one-key use.

## 4. Drive M1
Put the cursor in any text field (TextEdit, Chrome, Slack…), then **hold the
dictation key** (default **Fn / Globe**), speak a sentence, and release. Expect:
a recording indicator (notch overlay or bottom pill) → a brief spinner → the
cleaned-up text pasted at your cursor, in ~1 s.

- **No text field focused / a password field?** The text goes to the clipboard
  and a small card appears (below the notch, or above the pill) with a
  **Copy** button.
- **Fn doesn't trigger?** If macOS still opens the emoji/dictation picker, set
  *System Settings → Keyboard → "Press 🌐 key to" = Do Nothing*, or rebind to
  the `⌥Space` preset in Settings → Keybinds.
- **Cancel** mid-dictation with `Esc` or the pill's ✕.

## 5. What to watch / report back
- End-to-end latency (release → pasted). Target ≤ ~900 ms for a ~10 s clip.
- Injection correctness across your real apps (Chrome, Safari, Slack, Notes,
  VS Code, Terminal) — this feeds the P5 per-app injection matrix.
- The HUD pill: does it ever steal focus (does typing in Chrome keep working
  while the pill shows)? Path-B is designed never-key, but this needs eyes.

## Known limits (deferred to P5, none block M1)
- The idle drain loop rebuilds the view ~66×/s (battery cost) — the event-driven
  fast-path is the top P5 optimization.
- Settings + history persist (settings.json / history.jsonl under
  ~/Library/Application Support/Shriflow) and API keys live in the macOS
  Keychain. Dev caveat: ad-hoc rebuilds change the code signature, so macOS
  may re-prompt for Keychain access until you sign with a stable identity.
- The recording HUD shows AT THE NOTCH by default on notched MacBooks (pure
  black wings + a small equalizer; the copy card drops down below the notch).
  Settings → Behavior → "Recording indicator" switches Auto | Notch | Bottom.
- Realtime mode was removed by request — the app is batch-only
  (paste-on-release). Local model download is fully wired (real HF fetch +
  resume + SHA-256).

Once you've run M1 and grabbed a Groq key + (ideally) a Developer ID, the P5
pass — latency tuning, the injection QA matrix, signing/notarization, and the
persistence/fast-path follow-ons — can be done against real behavior.

# Shriflow â first run on your Mac

The app is feature-complete but the last mile (real hotkey/mic/injection, the
three TCC permissions, and a cloud API key) can only be exercised on your
machine. This is the checklist to get from a fresh checkout to **M1** â hold a
key, speak, and watch Groq-cleaned text paste into whatever you're typing in.

## 0. Prereqs (one-time)
- **Zig 0.16** (`brew install zig`) and **Xcode** command-line tools.
- **Native SDK CLI 0.4.1**: `npm i -g @native-sdk/cli`. The repo expects it at
  the committed symlink `vendor/native-sdk-cli`; recreate it if broken:
  `ln -sfn "$(npm root -g)/@native-sdk/cli" vendor/native-sdk-cli`
- Two keys (both free tiers) â the pipeline is **transcription â cleanup**:
  - **Transcription (STT):** a **Groq API key** (console.groq.com) for the
    default cloud Whisper â *or* skip it and use the on-device whisper model
    (Settings â Transcription â Local).
  - **Cleanup (LLM):** a **Vercel AI Gateway key** (vercel.com dashboard â AI
    Gateway) â the default cleanup runs the fast open model `openai/gpt-oss-20b`
    through the Gateway. To use ONE key instead, switch Settings â Formatting â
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
three in **System Settings â Privacy & Security**:
1. **Microphone** â to capture your voice.
2. **Accessibility** â to insert text into other apps (and for the event tap).
3. **Input Monitoring** â for the global hotkey (the event tap).

> â ï¸ **Dev-build caveat:** an ad-hoc-signed binary's TCC grants are tied to its
> code signature, so a plain `zig build` rebuild can *reset* these grants and
> make you re-approve. To avoid the churn, sign dev builds with a **stable
> self-signed identity** (or a real Developer ID once you have one) â see
> `tests/platform-qa.md`. If the hotkey or paste silently stops working after a
> rebuild, re-check these three toggles first.

## 3. Add your keys
Settings → Transcription: paste your Groq key (or pick Local + download a
model). Settings → Formatting: paste your Vercel AI Gateway key (default
cleanup = openai/gpt-oss-20b), or switch the provider to Groq for one-key use.

## 4. Drive M1
Put the cursor in any text field (TextEdit, Chrome, Slackâ¦), then **hold the
dictation key** (default **Fn / Globe**), speak a sentence, and release. Expect:
a dark pill at the bottom-center while recording â a brief spinner â the
cleaned-up text pasted at your cursor, in ~1 s.

- **No text field focused / a password field?** The text goes to the clipboard
  and a small card appears above the pill with a **Copy** button.
- **Fn doesn't trigger?** If macOS still opens the emoji/dictation picker, set
  *System Settings â Keyboard â "Press ð key to" = Do Nothing*, or rebind to
  the `â¥Space` preset in Settings â Keybinds.
- **Cancel** mid-dictation with `Esc` or the pill's â.

## 5. What to watch / report back
- End-to-end latency (release â pasted). Target â¤ ~900 ms for a ~10 s clip.
- Injection correctness across your real apps (Chrome, Safari, Slack, Notes,
  VS Code, Terminal) â this feeds the P5 per-app injection matrix.
- The HUD pill: does it ever steal focus (does typing in Chrome keep working
  while the pill shows)? Path-B is designed never-key, but this needs eyes.

## Known limits (deferred to P5, none block M1)
- The idle drain loop rebuilds the view ~66Ã/s (battery cost) â the event-driven
  fast-path is the top P5 optimization.
- History and settings don't yet persist across restarts (in-memory this
  session); the local model download UI is still a demo animation.
- Realtime "type as you speak" mode is stubbed; batch (paste-on-release) is
  complete.

Once you've run M1 and grabbed a Groq key + (ideally) a Developer ID, the P5
pass â latency tuning, the injection QA matrix, signing/notarization, and the
persistence/fast-path follow-ons â can be done against real behavior.

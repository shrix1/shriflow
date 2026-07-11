# Shriflow Ã¢ÂÂ first run on your Mac

The app is feature-complete but the last mile (real hotkey/mic/injection, the
three TCC permissions, and a cloud API key) can only be exercised on your
machine. This is the checklist to get from a fresh checkout to **M1** Ã¢ÂÂ hold a
key, speak, and watch Groq-cleaned text paste into whatever you're typing in.

## 0. Prereqs (one-time)
- **Zig 0.16** (`brew install zig`) and **Xcode** command-line tools.
- **Native SDK CLI 0.4.1**: `npm i -g @native-sdk/cli`. The repo expects it at
  the committed symlink `vendor/native-sdk-cli`; recreate it if broken:
  `ln -sfn "$(npm root -g)/@native-sdk/cli" vendor/native-sdk-cli`
- Two keys (both free tiers) Ã¢ÂÂ the pipeline is **transcription Ã¢ÂÂ cleanup**:
  - **Transcription (STT):** a **Groq API key** (console.groq.com) for the
    default cloud Whisper Ã¢ÂÂ *or* skip it and use the on-device whisper model
    (Settings Ã¢ÂÂ Transcription Ã¢ÂÂ Local).
  - **Cleanup (LLM):** a **Vercel AI Gateway key** (vercel.com dashboard Ã¢ÂÂ AI
    Gateway) Ã¢ÂÂ the default cleanup runs the fast open model `openai/gpt-oss-20b`
    through the Gateway. To use ONE key instead, switch Settings Ã¢ÂÂ Formatting Ã¢ÂÂ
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
three in **System Settings Ã¢ÂÂ Privacy & Security**:
1. **Microphone** Ã¢ÂÂ to capture your voice.
2. **Accessibility** Ã¢ÂÂ to insert text into other apps (and for the event tap).
3. **Input Monitoring** Ã¢ÂÂ for the global hotkey (the event tap).

> Ã¢ÂÂ Ã¯Â¸Â **Dev-build caveat:** an ad-hoc-signed binary's TCC grants are tied to its
> code signature, so a plain `zig build` rebuild can *reset* these grants and
> make you re-approve. To avoid the churn, sign dev builds with a **stable
> self-signed identity** (or a real Developer ID once you have one) Ã¢ÂÂ see
> `tests/platform-qa.md`. If the hotkey or paste silently stops working after a
> rebuild, re-check these three toggles first.

## 3. Add your keys
Settings â Transcription: paste your Groq key (or pick Local + download a
model). Settings â Formatting: paste your Vercel AI Gateway key (default
cleanup = openai/gpt-oss-20b), or switch the provider to Groq for one-key use.

## 4. Drive M1
Put the cursor in any text field (TextEdit, Chrome, SlackÃ¢ÂÂ¦), then **hold the
dictation key** (default **Fn / Globe**), speak a sentence, and release. Expect:
a dark pill at the bottom-center while recording Ã¢ÂÂ a brief spinner Ã¢ÂÂ the
cleaned-up text pasted at your cursor, in ~1 s.

- **No text field focused / a password field?** The text goes to the clipboard
  and a small card appears above the pill with a **Copy** button.
- **Fn doesn't trigger?** If macOS still opens the emoji/dictation picker, set
  *System Settings Ã¢ÂÂ Keyboard Ã¢ÂÂ "Press Ã°ÂÂÂ key to" = Do Nothing*, or rebind to
  the `Ã¢ÂÂ¥Space` preset in Settings Ã¢ÂÂ Keybinds.
- **Cancel** mid-dictation with `Esc` or the pill's Ã¢ÂÂ.

## 5. What to watch / report back
- End-to-end latency (release Ã¢ÂÂ pasted). Target Ã¢ÂÂ¤ ~900 ms for a ~10 s clip.
- Injection correctness across your real apps (Chrome, Safari, Slack, Notes,
  VS Code, Terminal) Ã¢ÂÂ this feeds the P5 per-app injection matrix.
- The HUD pill: does it ever steal focus (does typing in Chrome keep working
  while the pill shows)? Path-B is designed never-key, but this needs eyes.

## Known limits (deferred to P5, none block M1)
- The idle drain loop rebuilds the view ~66ÃÂ/s (battery cost) Ã¢ÂÂ the event-driven
  fast-path is the top P5 optimization.
- Settings + history now persist (settings.json / history.jsonl under
  ~/Library/Application Support/Shriflow) and API keys live in the macOS
  Keychain. Dev caveat: ad-hoc rebuilds change the code signature, so macOS
  may re-prompt for Keychain access until you sign with a stable identity.
- The recording HUD shows AT THE NOTCH by default on notched MacBooks (pure
  black wings + a small equalizer; the copy card drops down below the notch).
  Settings -> Behavior -> "Recording indicator" switches Auto | Notch | Bottom.
- Realtime mode was removed by request — the app is batch-only
  (paste-on-release). Local model download is fully wired (real HF fetch +
  resume + SHA-256); it needs a network run on your Mac to exercise end to end.

Once you've run M1 and grabbed a Groq key + (ideally) a Developer ID, the P5
pass Ã¢ÂÂ latency tuning, the injection QA matrix, signing/notarization, and the
persistence/fast-path follow-ons Ã¢ÂÂ can be done against real behavior.

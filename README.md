# Shriflow

A Wispr Flow-style dictation app for macOS: hold a key → speak → LLM-polished
text lands in whatever input you were using, in under a second. Local
(whisper.cpp) and cloud (Groq/Deepgram/OpenAI/Mistral/ElevenLabs) transcription,
batch and realtime delivery, minimal native UI.

Built with [Native SDK](https://native-sdk.dev) (vercel-labs/native): `.native`
markup + Zig, compiled to a real native binary. No Electron, no WebView.

**Read `PLAN.md` first** — product spec, frozen contracts (`src/contracts.zig`),
phase work orders, and the decision log. Agent skills live in
`.claude/skills/native-*` (regenerate: `native skills get core --full`).

## Dev commands

```bash
zig build                 # compile the app (ReleaseFast exe)
zig build test            # unit tests (run BOTH — lazy analysis differs)
zig build run             # launch
native check              # markup + model-contract + manifest validation
native dev                # hot-reload dev loop (edit src/app.native live)
zig build -Dautomation=true && ./zig-out/bin/shriflow &   # automation-enabled run
native automate wait && native automate assert 'Welcome back'
native validate app.zon
zig build -Dlocal-stt=true # include whisper.cpp local engine (from P2b)
```

Requirements: Zig 0.16, Xcode (SDK headers), `@native-sdk/cli` 0.4.1 (pinned
via the `vendor/native-sdk-cli` symlink — recreate with
`ln -sfn "$(npm root -g)/@native-sdk/cli" vendor/native-sdk-cli` if broken).

## Layout

```
src/contracts.zig   frozen cross-phase contracts — do not edit in phase work
src/main.zig        app root: Model, Msg, update (P4 owns UI parts)
src/session.zig     dictation state machine (P3)
src/platform/       hotkeys, mic, AX focus/inject, permissions, HUD host (P1)
src/engines/        cloud STT + formatter (P2a), whisper.cpp + models (P2b)
src/store/          settings, keychain keys, history/stats (P2c)
PLAN.md             the approved execution plan + decision log
```

# TASK — Changes 1–4 (owner-requested, Fable-architected)

Repo: `/Users/shri/Desktop/shri/shriflow` (main). Baseline HEAD `5a3ee4e`, green
(`zig build`, `zig build test` 160/161, `-Dlocal-stt`, `native check`,
`./scripts/verify.sh`). This is the authoritative spec; two Opus agents execute
it (§6 split). Keep every gate green after each commit-sized step.

## The four changes
1. **Cleanup formatter = Vercel AI Gateway + a fast open model.** Add a
   first-class `EngineId.vercel_gateway`; default formatter → `vercel_gateway` +
   `openai/gpt-oss-20b` at base URL `https://ai-gateway.vercel.sh/v1` (OpenAI
   Chat-Completions compatible, `Authorization: Bearer <AI_GATEWAY_API_KEY>`,
   model strings `creator/model`; Gateway auto-routes gpt-oss to Cerebras/Groq
   with fallback). Offer `openai/gpt-oss-120b` (quality alt). Keep Groq
   `llama-3.1-8b-instant` as the one-key alt; refresh Gemini ids to
   `gemini-3.1-flash-lite` / `gemini-2.5-flash-lite`. Our `format_openai_compat`
   already POSTs `{base}/chat/completions` — this is base-URL + model + key only.
2. **Remove ALL realtime/streaming.** Drop Deepgram + ElevenLabs entirely;
   delete the streaming contract (`Partial`, `SttEvent.partial`, `StreamSession`,
   `SttEngine.open_stream_fn`/`caps_fn`, `SttCaps`, `DeliveryMode`,
   `Settings.{delivery_mode,realtime_engine,realtime_model}`, `waveform_bars`);
   delete files `stt_deepgram.zig`, `stt_elevenlabs.zig`, `net_ws.zig`,
   `local_vad.zig`; strip local whisper's progressive path (keep batch). Settings
   schema stays v1 (the deserializer already defaults unknown/absent fields).
3. **Redesign the recording HUD pill** to the owner's reference: bigger dark
   pill (210×48), ~10 THICK rounded "equalizer" bars that ripple with the mic
   level (not thin dots), ✕ in a gray circle (left), ✓ in a solid white circle
   (right). Pure geometry/animation math in `platform/panel.zig` (+ tests);
   drawing in `platform/panel_shim.m`; tokens in `theme.zig`.
4. **Remove ALL dummy/seed UI.** `stats` → 0/0/0; `history` → empty (existing
   "No dictations yet" empty state); `dl_state`/`dl_pct` → honest not-installed
   (+ boot-time real install scan); delete the FAKE `download_model → dl_tick`
   progress animation (wire the real P2b downloader, else disable Download with
   an M2 caption — never fake progress/Installed). Update the P4 tests that
   assert seed values.

## Verified current state (from code)
- Only the BATCH pipeline is wired: `main.zig:kickoffTranscribe` calls
  `engine.transcribe` only; `openStream` is never called anywhere.
- Formatter is live/solid: frozen `Formatter` vtable, worker+watchdog `OneShot`
  race, 1.2 s deadline → raw, skip ≤3 words. Groq is the current default.
- HUD Path B: `panel_shim.m` `drawWaveBetween` = 16 thin bars (~2.1pt wide, ≤19pt
  tall in a 132×40 pill) — the "thin/sparse" look to replace. Levels via
  `shriflow_hud_set_level` (gain `rms*4`), 30 Hz decay `*0.90`.
- Seed data: `main.zig` Model defaults (`stats 18_432/128/7`, `ui.seed_history`,
  `dl_state {available,installed,downloading}`, `dl_pct {0,1,0.45}`) + fake
  `dl_tick` timer; `tests.zig` asserts these.

## §0 Impact map + safe order (Agent A, one connected component)
Order (green build per step): **C4a** de-seed + rewrite `tests.zig` (removes
`seed_history`'s `.engine=.deepgram` ref, unblocking the enum change) → **C2**
realtime removal (edit `contracts.zig` first, then fix all compile errors) →
**C1** gateway formatter + model-id refresh → **C4b** honest/real download states
(needs C2's reworked `handleEngine`). C3 (Agent B) runs fully in parallel.

## §1 Change 1 — files/edits
- `contracts.zig`: add `EngineId.vercel_gateway` (formatter-only group);
  `Settings` defaults `formatter_engine=.vercel_gateway`,
  `formatter_model="openai/gpt-oss-20b"`.
- `engines/format_openai_compat.zig` `default_base_urls`: add
  `.{ "vercel_gateway", "https://ai-gateway.vercel.sh/v1" }`. No protocol change.
- `engines/format.zig` `formatterFor`: `.vercel_gateway` → openai_compat arm.
- `engines/stt.zig` `engineFor`: `.vercel_gateway => null`.
- `ui.zig`: `engineName`→"Vercel AI Gateway", `engineShort`→"Gateway";
  `formatter_engines = {.vercel_gateway,.groq,.cerebras,.gemini}`;
  `formatterModels(.vercel_gateway)={openai/gpt-oss-20b "GPT-OSS 20B (fast)",
  openai/gpt-oss-120b "GPT-OSS 120B (quality)"}`;
  `formatterModels(.gemini)={gemini-3.1-flash-lite, gemini-2.5-flash-lite}`;
  `key_providers += .vercel_gateway`.
- `store/keys.zig` `accountName` + test; `store/settings.zig` default-asserts.
- Tests: `MockT` captures request URL → assert `.vercel_gateway` hits
  `…vercel.sh/v1/chat/completions` with `"model":"openai/gpt-oss-20b"`; gated
  live fixture `SHRIFLOW_LIVE_FMT=1 AI_GATEWAY_API_KEY=…` in `net_fixture.zig`.

## §2 Change 2 — exact removals (grep-verify at the end)
- `contracts.zig`: delete `DeliveryMode`, `Settings.{realtime_engine,realtime_model,
  delivery_mode}`, `Partial`, `SttEvent.partial`, `StreamSession`, `SttCaps`,
  `SttEngine.{caps_fn,open_stream_fn,caps,openStream}` (vtable →
  `{ctx,transcribe_fn}`), `waveform_bars`; remove `deepgram`,`elevenlabs` from
  `EngineId` (add `vercel_gateway` here per C1).
- `session.zig`: `Session.mode`; `begin(settings, now_ms, now_mono)` (drop mode);
  `freeOwned` `.partial` arm; fix the 2 tests calling `begin(…, .batch, …)`.
- `main.zig`: Msg `toggle_realtime_engine/pick_realtime_engine/toggle_realtime_mode`
  + arms; Model `realtimeEngineName/realtimeEngineOptions/pkRealtimeEngine/
  realtimeOn`; `firstRealtimeModel`; `beginRecording`→`g_session.begin` drops mode;
  `handleEngine` `.partial` arm.
- `ui.zig`: `Picker.realtime_engine`, `realtime_engines`, `realtimeModels()`;
  `cloud_engines={.groq,.openai,.mistral}`; `cloudModels` loses deepgram/elevenlabs;
  `key_providers={.groq,.openai,.mistral,.cerebras,.gemini,.vercel_gateway,.custom_compat}`;
  fix provider-rows test (edits `.deepgram` at idx1 → use `.openai`).
- `app.native`: delete "Realtime streaming provider" block + Behavior "Realtime
  dictation" switch row.
- `store/settings.zig`: Dto + serialize + deserialize lines for the 3 fields;
  roundtrip test.
- `engines/stt.zig`: drop deepgram/elevenlabs imports/arms/aggregator lines.
- **DELETE**: `stt_deepgram.zig`, `stt_elevenlabs.zig`, `net_ws.zig`, `local_vad.zig`.
- `stt_openai_compat.zig`: remove `caps_fn`/`open_stream_fn` fields.
- `stt_whispercpp.zig`: remove `pub const vad`; batch-only header.
- `local_whisper.zig`: remove `capsFn`/`openStreamFn`/`StreamCtx`/progressive
  section; keep batch. (Grep `vad\.` first — keep `local_vad.zig` only if the
  BATCH path uses it; it shouldn't.)
- `net_fixture.zig`: drop deepgram/elevenlabs from `probeSttKey` + test list.
- `store/keys.zig`: drop removed-id arms/tests.
- FINAL grep gate: `grep -rniE 'realtime|delivery_mode|DeliveryMode|StreamSession|Partial|openStream|open_stream|net_ws|deepgram|elevenlabs|SttCaps|caps_fn' src/` → only allowed remnant: `local_whisper.zig` `print_realtime` (a whisper.cpp C param) + intentional prose.

## §3 Change 3 — HUD (Agent B, disjoint files)
- `theme.zig` HUD block: `pill_width=210, pill_height=48, chip_diameter=32,
  chip_pad=8, wave_bars=10, wave_bar_width=5, wave_min_h=6, wave_max_h=28,
  wave_inner_pad=7`; `hud_cancel #3A3A3E→#44444A`; keep `hud_bg/hud_wave/hud_confirm`;
  delete the `waveform_bars=16` mirror comment (C2 removed the contracts const).
- `panel.zig`: extend `shriflow_theme_metric` ids 7–13 (wave_bars, wave_bar_width,
  wave_min_h, wave_max_h, chip_diameter, chip_pad, wave_inner_pad). New pure +
  `export` fns: `waveGain(rms)=clamp(pow(rms*6,0.7),0,1)` (`shriflow_wave_gain`),
  `barHeight(v,min,max)`, `barX(left,right,n,bar_w,i)` (centered, uniform, symmetric)
  — with unit tests (gain monotonic/clamped/silence→0; barHeight endpoints; barX
  fit/uniform/symmetry). pickScreen/origin tests unchanged.
- `panel_shim.m`: `n=MIN(theme_metric(7),16)`; `set_level`: `v=wave_gain(rms)`,
  shift-left over n, attack `gBars[n-1]=MAX(v, gBars[n-1]*0.72)` (rolling ~330 ms
  RMS history → ripple); `hud_tick` decay `*=0.86`; `drawPill` chips from metrics;
  `drawWaveBetween` loop `i<n`: rounded rect `{barX, mid-h/2, bar_w, h}` cap
  `bar_w/2`, fill C_WAVE; idle floor = 5×6 nubs; ✕ glyph 13→14, ✓ `size=chip*0.21`
  stroke 2.5, spinner radius 8→10. Card untouched. One repaint clock (don't add a
  2nd). Update the HUD section of `tests/platform-qa.md`.

## §4 Change 4 — de-seed
- `main.zig` Model: `stats=.{}`; `history:[0]ui.HistEntry=.{}` (empty →
  "No dictations yet"); `dl_state={.available,.available,.available}`,`dl_pct={0,0,0}`;
  boot-time real install scan (stat `models.modelPath` vs registry bytes → set
  `.installed`); DELETE `dl_tick` Msg+arm, the `.download_model` fake timer,
  `dl_timer_key`, and `"dl_tick"` from `Msg.view_unbound`.
- `.download_model` → real P2b downloader: add `EngineBus.dlSink` (session.zig,
  stamped seq 0) posting `EngineEvent.download` into `g_bus`; **hoist the
  `.download` case ABOVE the seq stale-guard in `handleEngine`** (else it's dropped
  once seq bumps). Fallback if the downloader needs unavailable context: disable
  Download + honest "arrives in M2" caption — never fake.
- `ui.zig`: rename `SeedEntry`→`HistEntry`; move `seed_history` into the test block
  as a local fixture; de-fake header comments.
- `tests.zig`: rewrite the seed-asserting tests to the honest empty state
  (assert "0"/"total words"/"No dictations yet"/absence of seed text; the
  download test must NOT mark installed or start `dl_timer_key`).
- Sweep gate: `grep -rnE 'seed_history|18_432|18,432|dl_tick' src/` → only the
  ui.zig test fixture remains.

**⚠ Agent A note:** a transient sandbox denial left `engines/models.zig` lines
121+ (the downloader body) un-audited. Before C4b, `grep 'pub fn' src/engines/models.zig`
and adapt the download wiring to the real entrypoint signature.

## §5 Green gates (every step)
`zig build` · `zig build test` · `zig build -Dlocal-stt=true` ·
`zig build test -Dlocal-stt=true` · `native check` · `native validate app.zon` ·
`bash scripts/verify.sh`.

## §6 Work split (two parallel Opus agents, max effort, worktrees)
- **Agent A — Core sweep (C2+C1+C4), Section-0 order.** Owns `contracts.zig`,
  `session.zig`, `main.zig`, `ui.zig`, `app.native`, `tests.zig`, `store/*`,
  `engines/*`. Additionally runs the `-Dlocal-stt` build+test.
- **Agent B — HUD (C3).** Owns `theme.zig`, `platform/panel.zig`,
  `platform/panel_shim.m`, `tests/platform-qa.md`. Reads `platform/module.zig`/`mic.zig`
  for context only. The single shared line (`contracts.waveform_bars` deletion)
  belongs to Agent A — B touches nothing outside its four files.
Disjoint file sets → parallel worktrees, no conflicts. Orchestrator merges A then
B (either order) and re-runs verify on main.

## §7 Needs the owner's Mac
HUD visual QA (Path B invisible to automation); live formatter latency
(`SHRIFLOW_LIVE_FMT=1 AI_GATEWAY_API_KEY=…`) + one dictation with the Gateway
selected; a post-C2 Fn-hold smoke; real-download check if wired. A Vercel AI
Gateway key (formatter) + a Groq key or local whisper (STT) are required to run it.

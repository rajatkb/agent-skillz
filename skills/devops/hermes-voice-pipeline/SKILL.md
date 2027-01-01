---
name: hermes-voice-pipeline
description: "Seamless hands-free voice for Hermes — Moonshine Streaming STT via a warm Unix-socket daemon (binary frames), continuous VAD listening, auto-start on session open, and steering-by-default so speech injects into a running turn instead of interrupting it."
tags: [hermes, voice, stt, moonshine, vad, daemon, steering, tui]
triggers:
  - setting up fast local voice input for Hermes (STT)
  - voice recording auto-stops too early / doesn't post transcripts
  - making voice mode continuous / hands-free (no Ctrl+B per utterance)
  - session should start with voice mode listening
  - want typing/speaking during a running turn to steer instead of interrupt
category: devops
---

# Hermes voice pipeline — Moonshine daemon + continuous VAD + steering

A complete, working recipe for a voice-first Hermes session:

```
mic (WSLg Pulse / native)
  → tools/voice_mode recorder + VAD (silence_threshold / silence_duration)
  → wav → Hermes command STT provider (`stt.providers.moonshine`)
      → moonshine_client.py (stdlib, ~30 ms)
          → AF_UNIX socket /tmp/moonshine-stt-<uid>.sock
          → moonshine_server.py daemon (Moonshine Streaming Small, GPU fp32, warm)
  → transcript → TUI auto-submits; if a turn is running → steered into it
  → microphone re-arms (continuous loop)
```

Bundled scripts (in `scripts/`): `moonshine_client.py`, `moonshine_server.py`, `moonshine_stt.py` (one-shot fallback).

## 1. Install the scripts + select the provider

```bash
cp scripts/moonshine_*.py ~/.hermes/scripts/
hermes config set stt.provider moonshine
hermes config set stt.language en
hermes config set stt.providers.moonshine.type command
hermes config set stt.providers.moonshine.command "python3 ~/.hermes/scripts/moonshine_client.py {input_path} {output_path}"
hermes config set stt.providers.moonshine.language en
hermes config set stt.providers.moonshine.timeout 120
```

- The command template needs a Python that can import `torch`/`transformers`/`av` (use the interpreter Hermes runs in, absolute path if `python3` on PATH is not it).
- First call downloads `moonshine-ai/moonshine-streaming-small` (123M, MIT, English-only) to the HF cache. Env knobs: `MOONSHINE_MODEL` (`moonshine-streaming-tiny` 34M / `-medium` 245M), `MOONSHINE_DEVICE` (`auto|cpu|cuda`), `MOONSHINE_IDLE_TIMEOUT` (seconds, default 1800).
- Revert: `hermes config set stt.provider local` (faster-whisper).

**Daemon design** — client spawns it lazily (no systemd), daemon exits itself after 30 min idle and unlinks the socket; warm model stays in GPU memory (~1.9 GB RSS, ~250 MB VRAM). Binary wire protocol, no JSON:

```
request : b"MSRQ" + uint32 LE payload_len + <raw audio file bytes>
response: b"MSRS" + uint8 status (0 ok, 1 error) + uint32 LE text_len + <utf-8 text>
ping    : b"MSPG" → b"MSPR"
```

Server decodes in memory (`av.open(io.BytesIO(data))` → 16 kHz mono float32), so no temp files and no path on the wire. Details + pitfalls: `references/moonshine-stt-wiring.md`.

## 2. Tune the VAD (auto-stop)

`tools/voice_mode` state machine: speech confirmed after >0.3 s above threshold (RMS on the int16 sample scale); after confirmation, dips below threshold only reset the silence timer when speech above threshold repeats for >0.3 s; stop fires after `silence_duration` s of frame-RMS ≤ threshold.

```bash
hermes config set voice.silence_threshold 200     # ~3× room noise floor (~50–75 on a laptop mic)
hermes config set voice.silence_duration 3.5      # 4.0 feels long, 2.0 cuts people off
hermes config set voice.beep_enabled false        # 880/660 Hz cues can crackle WSLg/Pulse sinks
```

- Defaults are 200 / 3.0. Setting the threshold too high (e.g. 1500) is the classic "**STT completes while I'm still speaking**" bug — quiet syllables count as silence and the recorder submits mid-sentence. Check the `voice:` block before blaming STT.
- Both keys are read by the TUI gateway on every `voice.record start`; config cache is mtime-keyed, so `hermes config set` hot-reloads (no restart). Verify with a fresh process: `python3 -c "import tui_gateway.server as s; print(s._voice_cfg_dict())"`.

## 3. Make the session start in voice mode (no Ctrl+B)

- **`HERMES_VOICE=1`** is the env gate both sides read at startup (frontend `process.env.HERMES_VOICE === "1"`; gateway `_voice_mode_enabled()`). Put it in a shell alias:
  `alias ht='HERMES_VOICE=1 hermes --tui'`
- **Auto-listen patch** (frontend, `hermes_cli/tui_dist/entry.js`, `useConfigSync` effect): when `HERMES_VOICE=1`, fire `gw2.request("voice.record", { action: "start", session_id: sid })` right after session bind → gateway emits `voice.status: listening` → mic opens by itself.
- **`/voice on` auto-start patch** (same bundle, `/voice` slash-command success branch `if (r.enabled)` + `if (action2 === "on")`): `ctx.voice.setRecording(true); ctx.gateway.rpc("voice.record", { action: "start", session_id: getUiState().sid }).then(ctx.guarded((r2) => applyVoiceRecordResponse(r2, true, ctx.voice, ctx.transcript.sys)))`.

## 4. Continuous listening (mic re-arms after every utterance)

- Gateway patch: `tui_gateway/server.py` `voice.record` → `start_continuous(..., auto_restart=True)`. After each transcript the loop waits for TTS playback to end, 0.3 s gap, restarts the mic, emits `voice.status: listening`.
- Each empty cycle is capped by `_max_wait = 15 s`; after `_CONTINUOUS_NO_SPEECH_LIMIT` consecutive empty cycles the loop halts and voice mode disables itself ("voice: no speech detected N times, continuous mode stopped"). Raise the limit (`hermes_cli/voice.py`, e.g. 3 → 6 ≈ 90 s grace) for a more forgiving session start; with the wake-word gate (§6a) set it to `10**9` so the mic never auto-offs.
- Add INFO logging next to `_debug` in `_continuous_on_silence` (`success`, `text_chars`, `err`) — `_debug` only prints with `HERMES_VOICE_DEBUG=1`. Keep a copy of the last wav (`/tmp/hermes_voice_last.wav`) before `os.unlink` for after-the-fact inspection.

## 5. Steering as the default busy-input behaviour

```bash
hermes config set display.busy_input_mode steer
```

- Values: `interrupt` (default: kills the turn + queues message), `queue`, **`steer`** (`session.steer` RPC → `agent.steer(text)` → appended to the last tool result of the next tool batch; the model sees it on its next iteration — no interrupt, no new user turn; falls back to queue if the agent rejects).
- With `steer`, typing or speaking while the agent works feeds the live turn — no `/steer` command needed.
- The TUI frontend caches `busyInputMode` at startup → restart the TUI (`hermes --tui --continue`) after changing it; `/busy status|steer|queue|interrupt` exists but does not repatch the live UI state. `display.busy_steer_ack_enabled: false` silences the "Steered into current run" note.

Patch snippets and the exact handler locations: `references/tui-patches-and-steering.md`.

## 6a. Wake-word gate (client-side)

The command STT provider receives one complete utterance WAV per call — there is no audio stream to the client — so the wake gate lives in `moonshine_client.py` after the daemon returns the transcript:

- `MOONSHINE_WAKE` env (default **`hey hermes`**; empty / `off` / `none` / `-` disables). The utterance transcript must match the phrase at its **start** (regex built from the phrase words with flexible separators + case-insensitive + tolerant leading/trailing punctuation).
- Match → the phrase is stripped and only the remainder is written to `{output_path}` (so "hey hermes, do X" submits "do X"). No match → an **empty** output file → `transcribe_audio` returns `success: False` (logs `Transcribing …` with no `Transcribed … (N chars)` line), the loop treats it as no-speech and silently re-arms.
- **Small STT models mangle proper-noun wake words.** Moonshine Streaming Small heard "hey hermes" as `"Hey, I'm Eskenny Hamey. Okay, I'm Eskenny Hamey. Try to listen to me."` and as `"Here means what time is it"`; 2 of 3 attempts MISSED on the exact-prefix gate (one worked verbatim: `"Hey Hermes what time is it?"`). Fix: fuzzy `wake_gate()` — exact phrase first, then greeting (`hey/hay/hi/ok/okay/yo`) + a *hermes-like* token within the next 4 words (`_hermes_like`: 3–9 letters, h-initial, contains `m`, ends `s/z/y/es/is`), or a hermes-like first word; strips repeated wake clauses in a loop (up to 3×). Verified: `"Hey, I'm Eskenny Hamey. Okay, I'm Eskenny Hamey. Try to listen to me."` → remainder `"Try to listen to me"`; `"Hey Hermes what time is it?"` → `"what time is it?"`.
- **Gate log** — every gated utterance appends `MATCH raw='…'` / `MISS raw='…'` (the RAW transcript, before stripping) to `~/.cache/moonshine-wake-gate.log` (`MOONSHINE_WAKE_LOG=0` disables). This is the first place to look when "the wake word isn't picked up": it shows exactly what the model heard (garbage name, empty, variant) vs. genuinely no speech.
- **Wake-phrase choice**: with a small local model prefer **common-word phrases** that transcribe identically every time — "hey computer", "hey robot", "hey python", "hey rocket", "hey jarvis" — over rare proper nouns like Hermes; calibrate empirically: say each candidate twice and read the gate log.
- Because dropped utterances count as empty cycles, keep the mic armed: `_CONTINUOUS_NO_SPEECH_LIMIT` in `hermes_cli/voice.py` set to `10**9` (no auto-off; voice mode then ends only on `/voice off` / Ctrl+B).
- Verified: full transcript → dropped (1-byte output); `MOONSHINE_WAKE="Mm-hmm"` on the same clip → stripped remainder (183 chars); `MOONSHINE_WAKE=off` → full 191-char text.

**Multi-phrase list + fuzzy matching (current):** `MOONSHINE_WAKE` is comma-separated; default = `hey computer, hey robot, hey python, hey jarvis, hey rocket, hey atlas, hey nova, hey dora, hey hermes`. The small Moonshine model mangles rare proper nouns (observed: "Hermes" → "Hamey"/"Eskenny Hamey", and "Here means"), so matching is: exact phrase regex, else greeting + a token that is exact or fuzzy-like a wake name (difflib ratio ≥0.82, plus a hermes-like heuristic), stripping repeated leading wake clauses. Every utterance appends `MATCH/MISS raw='…'` to `~/.cache/moonshine-wake-gate.log` (`MOONSHINE_WAKE_LOG=0` disables) — use it to see how the transcriber spelled the wake word and pick phrases it gets consistently.

## 7. Verify

```bash
# provider + live transcription through Hermes itself
python3 -c "from tools.transcription_tools import transcribe_audio, _load_stt_config, _get_provider; print(_get_provider(_load_stt_config())); print(transcribe_audio('/path/clip.wav'))"

# daemon health
python3 -c "import socket; s=socket.socket(socket.AF_UNIX); s.connect('/tmp/moonshine-stt-%d.sock'%__import__('os').getuid()); s.sendall(b'MSPG'); print(s.recv(4))"   # b'MSPR'

# what the last voice turn did
grep -E "Voice recording|Silence detected|Transcribed|continuous transcribe" ~/.hermes/logs/agent.log | tail -8
```

Expected log shape per utterance: `Voice recording started` … `Silence detected (3.5s), auto-stopping` → `Voice recording stopped (Ns, M samples)` → `Transcribed recording_*.wav via command STT provider 'moonshine' (K chars)` → `Voice recording started` (re-armed).

Measured on a 15.1 s clip (RTX 5070 Ti, fp32): warm call 0.40–0.43 s end-to-end (RTF ≈ 0.026, ~38× realtime); cold spawn 8.1 s (model load 2.6 s + warmup 1.7 s); live 5.7–22.9 s utterances: stop→transcript 0.21–0.37 s (daemon 0.18–0.34 s) → user-perceived delay = silence window (3.5 s) + ~0.2–0.4 s ≈ 3.7–3.9 s.

## Pitfalls (all hit in practice)

- `os.environ.setdefault("CUDA_VISIBLE_DEVICES", "0")` is a **no-op** if the shell exports an empty `CUDA_VISIBLE_DEVICES` → torch silently runs CPU. Set it when falsy before importing torch.
- fp16 on CUDA breaks in transformers 5.2x (`expected mat1 and mat2 to have the same dtype … float != c10::Half`) → stay fp32 (~0.4 s/clip anyway).
- `with conn:` in a socket handler closes the socket before `sendall` → empty reply. Close explicitly; `str(e) or repr(e)` for empty-message exceptions.
- Unpack length fields with `struct.unpack("<I", recv_exact(...))` — tuple-unpacking bytes raises ValueError and closes mid-transfer → client `Broken pipe`.
- "Recorded but didn't post": a `Transcribing …` line with **no** `Transcribed … (N chars)` after it means `transcribe_audio` returned empty/error (empty transcript → `_read_command_stt_output` raises; the error path logs nothing at INFO). A 15 s clip "transcribed" in ~0.1 s = model emitted EOS immediately → the audio was silence/noise. Check the timeline (did the loop auto-off before the user spoke?) and keep the wav.
- Recorder `stop()` discards audio when peak RMS < threshold ("Recording too quiet … discarding") — a short quiet clip never reaches STT by design.
- **Wake-gate drop and no-speech look identical in the log** — both are `continuous transcribe -> success=False text_chars=0 err='Command STT provider wrote no output file…'` plus a daemon line `transcribed NNNB in 0.08 s` (immediate EOS). After enabling the gate the user reported "I'm speaking but STT never starts"; the gate was innocent: the captured clips were noise (peak RMS ~489, avg ~112; room floor 50–90, real speech peaks in the thousands). Debug order: (1) loop log, (2) RMS of `/tmp/hermes_voice_last.wav`, (3) daemon on a known-good clip, (4) gate regex on sample strings, (5) Windows capture if near-silent. Replay the last clip with `MOONSHINE_WAKE=off` to see what was actually heard. Details: `references/wake-gate-triage.md`.
- TUI config is hot (mtime cache) but **code patches are not**: restart the TUI (new `hermes --tui`/node/tui_gateway PIDs) after patching `entry.js` / `server.py` / `voice.py`. All three live in site-packages → lost on pip upgrade; keep backups and re-apply.
- Set `HERMES_VOICE=1` via the alias so the gateway Python inherits the env (it spawns as a child of `hermes --tui`).

## Working preference notes

- Audio/byte transport: **length-prefixed binary frames, not JSON**.
- Lifecycle: lazy, client-spawned daemons that self-exit on idle (no systemd unit) and unlink their sockets.
- Model ids/params come from env vars (`MOONSHINE_MODEL`), never hardcoded in scripts.

## References

- `references/moonshine-stt-wiring.md` — why Moonshine Streaming, scripts behaviour, config, measured timings, verification, pitfalls.
- `references/continuous-voice-loop-debug.md` — continuous-loop state machine, the empty-transcript trap, log timeline, triage commands.
- `references/tui-patches-and-steering.md` — the four bundled-file patch snippets (`entry.js` ×2, `tui_gateway/server.py`, `hermes_cli/voice.py`) + `busy_input_mode` semantics.
- `references/wake-gate-triage.md` — client-side wake gate code + unit check, verified runs, and the "I'm speaking but STT never starts" triage (log signatures, RMS thresholds, daemon/gate sanity order).
- Mic-side triage lives in `hermes-voice-mode`: `references/voice-input-diagnostics.md` (RMS/flatness reference levels, `scripts/mic_probe.py` live probe, Windows default-capture check via `scripts/default_capture_probe.cs`, WSL play+capture saturation pitfall).

---
name: hermes-voice-pipeline
description: "Seamless hands-free voice for Hermes — custom STT daemon (TinyASR int4 default, Moonshine fp32 optional) over a Unix socket with binary frames, continuous VAD listening, auto-start on session open, and steering-by-default so speech injects into a running turn instead of interrupting it."
tags: [hermes, voice, stt, tinyasr, moonshine, vad, daemon, steering, tui]
triggers:
  - setting up fast local voice input for Hermes (STT)
  - voice recording auto-stops too early / doesn't post transcripts
  - making voice mode continuous / hands-free (no Ctrl+B per utterance)
  - session should start with voice mode listening
  - want typing/speaking during a running turn to steer instead of interrupt
  - user asks for a wake word / "hey hermes" activation for voice mode (tried and removed — see §6a)
  - user complains about voice end-of-utterance lag / VAD pause tradeoff
category: devops
---

# Hermes voice pipeline — custom STT daemon (TinyASR default) + continuous VAD + steering

A complete, working recipe for a voice-first Hermes session:

```
mic (WSLg Pulse / native)
  → tools/voice_mode recorder + VAD (silence_threshold / silence_duration)
  → wav → Hermes command STT provider (`stt.providers.custom_stt`)
      → custom_stt_client.py (stdlib, ~30 ms)
          → AF_UNIX socket /tmp/custom-stt-<uid>.sock
          → custom_stt_server.py daemon
              backend=tinyasr (default): tinyasr_worker.py under py3.12 (~95 MB RSS)
              backend=moonshine: Moonshine Streaming Small fp32 GPU (~1.9 GB RSS)
  → transcript → TUI auto-submits; if a turn is running → steered into it
  → microphone re-arms (continuous loop)
```

Bundled scripts (in `scripts/`): `custom_stt_client.py`, `custom_stt_server.py`, `tinyasr_worker.py`, `custom_stt.py` (one-shot moonshine fallback), plus diagnostics `mic_probe.py` (live mic RMS probe), `voice_latency.py` (silence→transcript latency from the log), `verify_voice_chain.py` (devices → 3 s capture → whisper), `windows/default_capture_probe.cs` (default capture endpoint / volume / mute via csc.exe).

## 1. Install the scripts + select the provider

```bash
cp scripts/custom_stt_{client,server}.py scripts/custom_stt.py scripts/tinyasr_worker.py ~/.hermes/scripts/
hermes config set stt.provider custom_stt
hermes config set stt.language en
hermes config set stt.providers.custom_stt.type command
hermes config set stt.providers.custom_stt.command "env CUSTOM_STT_BACKEND=tinyasr python3.11 ~/.hermes/scripts/custom_stt_client.py {input_path} {output_path}"
hermes config set stt.providers.custom_stt.language en
hermes config set stt.providers.custom_stt.timeout 120
```

- The client is **stdlib-only** and only forwards bytes; the backend choice rides in the env (`CUSTOM_STT_BACKEND`) inherited by the spawned daemon. Older `MOONSHINE_*` env vars are still read as fallbacks.
- **TinyASR backend (default since Jan 2027)**: needs a **Python ≥ 3.12 runtime** (the PyPI `tinyasr` wheel is `cp312-abi3`). Install once: `env -u PYTHONPATH python3.12 -m pip install --only-binary=:all: tinyasr` (pulls `av 19.2.0`; **the wheel embeds the Rust engine — no Rust/cargo needed**). First use downloads the model pack (`en-es-it-pt`, ~31 MiB gz) into `~/.cache/tinyasr` (33 MB on disk). The py3.11 daemon spawns `tinyasr_worker.py` under the py3.12 interpreter once (env `CUSTOM_STT_TINYASR_PYTHON`, default `/home/<user>/.asdf/installs/python/3.12.0/bin/python3`; `PYTHONPATH` is stripped from its env). Knobs: `CUSTOM_STT_TINYASR_MODEL` (default `en-es-it-pt`), `CUSTOM_STT_TINYASR_THREADS` (default 4), `CUSTOM_STT_LANGUAGE` (default en).
- **Moonshine backend (optional)**: `CUSTOM_STT_BACKEND=moonshine` — the py3.11 daemon loads `moonshine-ai/moonshine-streaming-small` (140M params, MIT, English-only) in-process via transformers, fp32 on CUDA. Needs `torch`/`transformers`/`av` in the py3.11 runtime. Knobs: `CUSTOM_STT_MODEL` / `MOONSHINE_MODEL`, `CUSTOM_STT_DEVICE` / `MOONSHINE_DEVICE`.
- Idle-exit: `CUSTOM_STT_IDLE_TIMEOUT` / `MOONSHINE_IDLE_TIMEOUT` (default 1800 s = 30 min).
- Revert: `hermes config set stt.provider local` (faster-whisper).

**Daemon design** — client spawns it lazily (no systemd), daemon exits itself after 30 min idle and unlinks the socket; log at `~/.cache/custom-stt.log`. Warm model stays in memory. Binary wire protocol, no JSON:

```
request : b"CSRQ" + uint32 LE payload_len + <raw audio file bytes>
response: b"CSRS" + uint8 status (0 ok, 1 error) + uint32 LE text_len + <utf-8 text>
ping    : b"CSPG" → b"CSPR"
```

Client reads the audio file and sends raw bytes; server (tinyasr worker decodes via bundled `av`; moonshine via `av.open(io.BytesIO(data))`) returns plain text. Details + pitfalls: `references/custom-stt-wiring.md`.

### Benchmark: TinyASR vs Moonshine (Jan 2027, FLEURS en dev, 30 clips, 277.5 s audio, peak-normalized)

| | TinyASR int4, CPU 4 thr | Moonshine streaming-small fp32 GPU |
|---|---|---|
| Cold load | 0.4–0.5 s | 9–12 s (+ ~8 s torch import) |
| Median latency | 79 ms | 182 ms |
| p90 latency | 138–219 ms | 279–301 ms |
| RTF | ~100× | ~49× |
| RSS | ~95 MB | ~1.9–2.0 GB |
| Mean WER | 9.8% | 24.6% |

- Moonshine accuracy is dragged down by truncation/empty output on several 10–15 s clips (returned "Thank you." / half sentences) in the daemon's direct-generate path.
- TinyASR drops very quiet audio (peak < ~-37 dBFS) because its Silero VAD ignores it — peak-normalize clips when benchmarking; a normal mic path (VAD 200 RMS threshold, speech peaks in the thousands) is fine.
- Harness: `~/tmp/stt_bench/bench.py` + `results.json` (machine-local, not shipped).

## 2. Tune the VAD (auto-stop)

`tools/voice_mode` state machine: speech confirmed after >0.3 s above threshold (RMS on the int16 sample scale); after confirmation, dips below threshold only reset the silence timer when speech above threshold repeats for >0.3 s; stop fires after `silence_duration` s of frame-RMS ≤ threshold.

```bash
hermes config set voice.silence_threshold 200     # ~3× room noise floor (~50–75 on a laptop mic)
hermes config set voice.silence_duration 2.5      # Jan 2027: 3.5 → 3.0 → 2.5 latency trim (2.0 "too small")
hermes config set voice.beep_enabled false        # 880/660 Hz cues can crackle WSLg/Pulse sinks
```

- Defaults are 200 / 3.0. Setting the threshold too high (e.g. 1500) is the classic "**STT completes while I'm still speaking**" bug — quiet syllables count as silence and the recorder submits mid-sentence. Check the `voice:` block before blaming STT.
- Both keys are read by the TUI gateway on every `voice.record start`; config cache is mtime-keyed, so `hermes config set` hot-reloads (no restart). Verify with a fresh process: `python3 -c "import tui_gateway.server as s; print(s._voice_cfg_dict())"`.
- **Pause vs done tradeoff (known, accepted)**: VAD is amplitude-only, so any mid-sentence pause ≥ `silence_duration` submits early. The semantic fix exists in TinyASR — its streaming API has a trained **end-of-turn head** (`eou` events: p > 0.5 = sentence ends; mid-thought resumes mark the last word `...` / emit `Commit` only when done — verified with `tinyasr.Model.stream()` on a pause-containing clip, see `references/custom-stt-wiring.md`). It would need a patch to forward live mic frames from `AudioRecorder._callback` to a persistent stream in the daemon (recorder callback already gets 10–30 ms PCM blocks; nothing streams live today). **Not implemented** — user decided the current 2.5 s VAD is fine; keep this as the design if asked again.

## 3. Make the session start in voice mode (no Ctrl+B)

- **`HERMES_VOICE=1`** is the env gate both sides read at startup (frontend `process.env.HERMES_VOICE === "1"`; gateway `_voice_mode_enabled()`). Put it in a shell alias:
  `alias ht='HERMES_VOICE=1 hermes --tui'`
- **Auto-listen patch** (frontend, `hermes_cli/tui_dist/entry.js`, `useConfigSync` effect): when `HERMES_VOICE=1`, fire `gw2.request("voice.record", { action: "start", session_id: sid })` right after session bind → gateway emits `voice.status: listening` → mic opens by itself.
- **`/voice on` auto-start patch** (same bundle, `/voice` slash-command success branch `if (r.enabled)` + `if (action2 === "on")`): `ctx.voice.setRecording(true); ctx.gateway.rpc("voice.record", { action: "start", session_id: getUiState().sid }).then(ctx.guarded((r2) => applyVoiceRecordResponse(r2, true, ctx.voice, ctx.transcript.sys)))`.

## 4. Continuous listening (mic re-arms after every utterance)

- Gateway patch: `tui_gateway/server.py` `voice.record` → `start_continuous(..., auto_restart=True)`. After each transcript the loop waits for TTS playback to end, 0.3 s gap, restarts the mic, emits `voice.status: listening`.
- Each empty cycle is capped by `_max_wait = 15 s`; after `_CONTINUOUS_NO_SPEECH_LIMIT` consecutive empty cycles the loop halts and voice mode disables itself. It is currently `10**9` (raised while the wake gate was live) so the mic never auto-offs — kept after the gate was removed so continuous listening never times out.
- Add INFO logging next to `_debug` in `_continuous_on_silence` (`success`, `text_chars`, `err`) — `_debug` only prints with `HERMES_VOICE_DEBUG=1`. Keep a copy of the last wav (`/tmp/hermes_voice_last.wav`) before `os.unlink` for after-the-fact inspection.

## 5. Steering as the default busy-input behaviour

```bash
hermes config set display.busy_input_mode steer
```

- Values: `interrupt` (default: kills the turn + queues message), `queue`, **`steer`** (`session.steer` RPC → `agent.steer(text)` → appended to the last tool result of the next tool batch; the model sees it on its next iteration — no interrupt, no new user turn; falls back to queue if the agent rejects).
- With `steer`, typing or speaking while the agent works feeds the live turn — no `/steer` command needed.
- The TUI frontend caches `busyInputMode` at startup → restart the TUI (`hermes --tui --continue`) after changing it; `/busy status|steer|queue|interrupt` exists but does not repatch the live UI state. `display.busy_steer_ack_enabled: false` silences the "Steered into current run" note.

Patch snippets and the exact handler locations: `references/tui-patches-and-steering.md`.

## 6a. Wake-word gate — tried and removed (Jan 2027)

A client-side wake gate was built in `custom_stt_client.py` (exact phrase → fuzzy wake-name match → `MATCH/MISS` log) and tested with a multi-phrase list (`hey computer, hey robot, hey python, hey jarvis, hey rocket, hey atlas, hey nova, hey dora, hey hermes`). It was **removed the next day at the user's request**: the wake step added friction and the small model still mangled names. Post-mortem + triage: `references/wake-gate-triage.md` (historical — the `MOONSHINE_WAKE` env var no longer exists).

Current behaviour: **no wake gate** — `custom_stt_client.py` writes the daemon transcript as-is, every utterance submits, and the mic re-arms immediately. `_CONTINUOUS_NO_SPEECH_LIMIT = 10**9` in `hermes_cli/voice.py` keeps the mic armed indefinitely; `/voice off` (or Ctrl+B) stops it. To stop ambient speech from submitting, disable voice mode or mute the mic. **Do not re-add a wake gate unless the user explicitly asks** — they tried it for a day and asked for it to be removed (a wake gate can be recovered from git history if ever needed).

## 7. Verify

```bash
# provider + live transcription through Hermes itself
python3 -c "from tools.transcription_tools import transcribe_audio, _load_stt_config, _get_provider; print(_get_provider(_load_stt_config())); print(transcribe_audio('/path/clip.wav'))"

# daemon health
python3 -c "import socket; s=socket.socket(socket.AF_UNIX); s.connect('/tmp/custom-stt-%d.sock'%__import__('os').getuid()); s.sendall(b'CSPG'); print(s.recv(4))"   # b'CSPR'

# what the last voice turn did
grep -E "Voice recording|Silence detected|Transcribed|continuous transcribe" ~/.hermes/logs/agent.log | tail -8
```

Expected log shape per utterance (tinyasr backend): `Voice recording started` … `Silence detected (2.5s), auto-stopping` → `Voice recording stopped (Ns, M samples)` → `Transcribed recording_*.wav via command STT provider 'custom_stt' (K chars)` → `Voice recording started` (re-armed).

**Measured latency split (Jan 2027, agent.log, tinyasr)**: silence-detect → transcript-ready **0.05–0.25 s** (daemon itself 0.01–0.11 s; older moonshine runs 0.21–0.37 s); transcript → agent turn context ~11 ms; turn context → API request open ~40 ms. User-perceived wait from last word = `silence_duration` (2.5 s) + ~0.25 s ≈ **2.8 s**; the next visible block is LLM time-to-first-token (~4–5 s on a 124k-token history). Run `python3 ~/.hermes/skills/devops/hermes-voice-mode/scripts/voice_latency.py` after any "how long does voice take" question.

## Pitfalls (all hit in practice)

- **No gate ⇒ everything the mic hears submits.** At one point a YouTube ad playing on the speakers arrived as a *user* message (\"Where do you invest…\"). So: `/voice off` (or mute) before playing media out loud, expect bogus \"user\" turns from your own playback, and when a voice-transcribed instruction is ambiguous or surprising, restate your reading and confirm before acting on it.
- **Empty transcript when the clip starts with long silence (Moonshine backend only)** — Moonshine Streaming emits EOS right away if a clip opens with seconds of silence/noise (observed: 8.9 s recording with speech starting at 4 s → `''`; the 4 s crop around the speech → \"Hello can you hear me\"). Fix is in the daemon: `trim_silence()` (applied only on the moonshine path) crops to the first/last 20 ms frame with RMS > max(0.005, 3×median floor) ± 0.3 s padding before `processor(...)`. TinyASR has built-in Silero VAD, no trimming needed (but it silently drops clips whose peak < ~-37 dBFS).
- **Moonshine backend truncates long clips** — on 10–15 s FLEURS clips several outputs collapsed to \"Thank you.\" / half sentences in the daemon's direct-generate path. Another reason TinyASR is the default.
- **`CUDA_VISIBLE_DEVICES` is set to \"\" in this WSL shell** → `os.environ.setdefault(...,\"0\")` is a no-op; torch runs on CPU silently. The daemon sets it when falsy **before** importing torch.
- **fp16 on CUDA breaks** in transformers 5.2x (`float != c10::Half`) → moonshine backend stays fp32 (~0.4 s/clip anyway).
- **py3.12 pip is poisoned by the 3.11 PYTHONPATH**: `python3.12 -m pip ...` throws `module 'pkgutil' has no attribute 'ImpImporter'` until you run it with `env -u PYTHONPATH` (the worker spawn strips PYTHONPATH the same way). The py3.12 env has no numpy — `tinyasr_worker.py` uses only stdlib + the wheel's `av` (it writes the clip bytes to a temp file; `av` probes content, extension doesn't matter).
- **`tinyasr` has no `python -m tinyasr`** — use the `tinyasr` console script (in the 3.12 bin dir) or the Python API (`Model(...).transcribe(path, language="en")`); `Model(pack, threads=N)` downloads+verifies packs into `~/.cache/tinyasr`.
- **`with conn:` in a socket handler closes before `sendall`** → empty reply; always close after sending. Unpack length fields with `struct.unpack(\"<I\", recv_exact(...))` (tuple-unpacking bytes raises ValueError → broken pipe).
- **pgrep/pkill self-match**: `pgrep -f custom_stt_server` inside a `bash -c` whose text contains that string matches the wrapper shell and kills your own command (exit -15). Use the bracket trick (`[c]ustom_stt_server`) and `pkill -f '[c]ustom_stt_server.py'`.
- **Client-spawned daemon inheritance**: the daemon is spawned by the client with `os.environ` inherited — so `env CUSTOM_STT_BACKEND=...` placed on the *client* command line selects the backend for the daemon too. If a daemon is already on the socket, it answers with whatever backend it was started with (kill it to switch: `pkill -f '[c]ustom_stt_server.py'`; the client respawns next call).
- **TUI config is hot (mtime cache) but code patches are not**: restart the TUI (`hermes --tui --continue`) after patching `entry.js` / `server.py` / `voice.py`. All three live in site-packages → lost on pip upgrade; re-apply from `hermes-tui-configuration` → `references/busy-input-steering-and-tui-patches.md` + this skill's patches.
- Recorder `stop()` discards audio when peak RMS < threshold (\"Recording too quiet … discarding\") — a short quiet clip never reaches STT by design.
- **\"I'm speaking but nothing posts\" — debug in this order**: (1) loop log (`Silence detected` → `continuous transcribe -> success=…`), daemon log `transcribed NNNB in 0.08 s` ⇒ immediate EOS ⇒ audio has no speech; (2) RMS of `/tmp/hermes_voice_last.wav` (room floor 50–90, noise peaks ~400, speech peaks thousands); (3) daemon on a known-good clip; (4) replay last clip `python3.11 ~/.hermes/scripts/custom_stt_client.py /tmp/hermes_voice_last.wav /tmp/x.txt`; (5) mic/capture diagnostics: `hermes-voice-mode` → `references/voice-input-diagnostics.md`.
- Set `HERMES_VOICE=1` via the alias so the gateway Python inherits the env (it spawns as a child of `hermes --tui`).

## Working preference notes

- Audio/byte transport: **length-prefixed binary frames, not JSON**.
- Lifecycle: lazy, client-spawned daemons that self-exit on idle (no systemd unit) and unlink their sockets.
- Model ids/params come from env vars / args (`CUSTOM_STT_TINYASR_MODEL`, `CUSTOM_STT_MODEL`), never hardcoded in scripts; defaults exist.
- **Verify before declaring:** after editing bundle/gateway/voice/daemon code run static checks (`node --check entry.js`, `ast.parse(...)`), unit-test matching/gating logic, and exercise the real path (`tools.transcription_tools.transcribe_audio`) before claiming it works.
- **Do not propose swapping the STT model when the current size works** — the user pushed back on trying the 245M moonshine model and on later re-swaps. Also: a wake-word gate was tried and removed (§6a) — rollback is a legitimate outcome; if a feature adds friction, propose removal rather than iterating endlessly.
- Voice-latency asks: measure from `agent.log` first (the VAD window dominates, not STT); user prefers small single-step trims (3.5 → 3.0 → 2.5), each verified hot-reload.

## References

- `references/custom-stt-wiring.md` — daemon/client/worker behaviour, both backends, protocol, config, measured timings + benchmark, pitfalls.
- `references/continuous-voice-loop-debug.md` — continuous-loop state machine, the empty-transcript trap, log timeline, triage commands.
- `references/tui-patches-and-steering.md` — the four bundled-file patch snippets (`entry.js` ×2, `tui_gateway/server.py`, `hermes_cli/voice.py`) + `busy_input_mode` semantics.
- `references/wake-gate-triage.md` — **historical** (gate removed, see §6a): wake gate code + unit check, verified runs, and the \"I'm speaking but STT never starts\" triage (log signatures, RMS thresholds, daemon/gate sanity order).
- `references/voice-input-diagnostics.md` — mic-side triage: RMS/flatness reference levels, live probe usage, Windows default-capture check, WSL play+capture saturation pitfall, and the intermittent \"quiet capture after TUI restart\" episode (§8).

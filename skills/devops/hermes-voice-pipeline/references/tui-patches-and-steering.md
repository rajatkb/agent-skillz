# TUI patches & steering — verified Jan 2027

Two code surfaces, both pip-installed and both loaded at process start:

- Python gateway: `<site-packages>/tui_gateway/server.py` (spawned as `python3 -m tui_gateway.entry`).
- Frontend: `<site-packages>/hermes_cli/tui_dist/entry.js` — a readable ~3.4 MB bundle (Ink/React), launched as `node --expose-gc .../tui_dist/entry.js`.

**Code patches are NOT hot** — restart the TUI after editing either file; confirm new PIDs with
`ps -eo pid,lstart,args | grep -E "hermes --tui|tui_dist/entry.js|tui_gateway.entry"`.
Config (`~/.hermes/config.yaml`) IS hot (`tui_gateway._load_cfg()` caches on `(path, mtime, size)` and `_voice_cfg_dict()` is called on every `voice.record start`).

## Patching recipe

```python
p = ".../hermes_cli/tui_dist/entry.js"
s = open(p, encoding="utf-8", errors="ignore").read()
old = '''...exact snippet...'''
assert s.count(old) == 1
import shutil; shutil.copy2(p, p + ".orig-<tag>")   # keep a backup for revert
open(p, "w", encoding="utf-8").write(s.replace(old, new))
```

Validate: `node --check entry.js`; `python -c "import ast; ast.parse(open('server.py').read())"`.
Revert = copy the `.orig-<tag>` back. Re-apply after `hermes update` / pip upgrade.

## Patch 1 — `/voice on` auto-starts listening

In the `/voice` slash-command success branch (`entry.js`), inside `if (r.enabled)` after the `sys(...)` lines:

```js
if (action2 === "on") {
  ctx.voice.setRecording(true);
  ctx.gateway.rpc("voice.record", { action: "start", session_id: getUiState().sid }).then(
    ctx.guarded((r2) => { applyVoiceRecordResponse(r2, true, ctx.voice, ctx.transcript.sys); })
  ).catch((e) => { ctx.voice.setRecording(false); ctx.transcript.sys(`voice error: ${e.message}`); });
}
```

`applyVoiceRecordResponse(response, starting, voice, sys)` is a top-level function in the bundle.

## Patch 2 — session-start auto-listen (`HERMES_VOICE=1`)

In `entry.js` `useConfigSync` effect (runs when `sid` exists):

```js
setVoiceEnabled(process.env.HERMES_VOICE === "1");
if (process.env.HERMES_VOICE === "1") {
  gw2.request("voice.record", { action: "start", session_id: sid }).catch(() => {});
}
```

Gateway emits `voice.status: listening` → frontend flips recording state; no `applyVoiceRecordResponse` needed. Works because the gateway Python inherits env from `hermes --tui` (alias: `HERMES_VOICE=1 hermes --tui`).

## Patch 3 — gateway continuous loop

`tui_gateway/server.py`, in the `voice.record` handler: `start_continuous(..., auto_restart=False)` → `auto_restart=True`.

With `auto_restart=True`: after each transcript the loop waits for `_tts_playing` to clear, sleeps 0.3 s, calls `rec.start()` + `on_status("listening")`; resets the no-speech counter on speech; halts after `_CONTINUOUS_NO_SPEECH_LIMIT` consecutive empty cycles (each `_max_wait = 15 s`) → emits `voice.transcript {no_speech_limit: true}` → frontend prints "voice: no speech detected N times, continuous mode stopped" and sets voice disabled. The `voice.status` events (`listening` / `transcribing` / `idle`) already drive the recording/processing indicators.

## Patch 4 — `hermes_cli/voice.py` loop hygiene (in `_continuous_on_silence`)

- `_CONTINUOUS_NO_SPEECH_LIMIT = 3` → `6` (~90 s grace before voice mode disables itself).
- INFO log next to the existing `_debug`:
  `logger.info("continuous transcribe -> success=%s text_chars=%d err=%r", success, len(text), err)`
- Copy each wav to `/tmp/hermes_voice_last.wav` before `os.unlink(wav_path)` so audio can be inspected after the fact.

## Note — `voice.transcript` auto-submits

The `voice.transcript` handler in `entry.js` does `setInput(""); setTimeout(() => submitRef.current(text), 0);` — no config knob; keep it (it also flips the processing UI state). Draft-only alternative (append to composer, press Enter): replace with
`setInput((prev) => { const p = String(prev ?? "").trim(); return p ? p + " " + text : text; });`

## Busy-input steering (`display.busy_input_mode`)

| value | Enter while a turn is running |
|---|---|
| `interrupt` (default) | `agent.interrupt()` + message queued for the next turn |
| `queue` | message queued, no interrupt |
| **`steer`** | `session.steer` RPC → `agent.steer(text)`; text is stashed in `_pending_steer` and appended to the LAST tool result of the next tool batch, seen by the model on its next iteration — no interrupt, no new user turn. If `steer()` returns False → falls through to queue. |

- `agent.interrupt()` drops `_pending_steer` — a steer sent right before a manual stop won't land.
- Set: `hermes config set display.busy_input_mode steer` (also `display.busy_steer_ack_enabled: false` to suppress the "Steered into current run" note).
- Runtime: `/busy [queue|steer|interrupt|status]`; the frontend caches `busyInputMode` in UI state at startup and its `handleBusyInput()` branches on that cached value (`session.steer` RPC only when "steer") → restart the TUI after changing mode.
- Gateway method map: `@method("voice.record")` → `hermes_cli.voice.start_continuous(on_transcript=…, on_status=…, on_silent_limit=…, silence_threshold=cfg, silence_duration=cfg, auto_restart=…)`; `@method("voice.toggle")`; `@method("voice.tts")`; `@method("session.steer")`.

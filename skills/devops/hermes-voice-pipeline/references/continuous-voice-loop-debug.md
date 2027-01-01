# Continuous voice loop: "it recorded but didn't post" — forensics (Dec 2026)

Companion to the "Beeps, continuous mode, and 'it recorded but didn't post'" section of SKILL.md.
Code: `hermes_cli/voice.py` (`start_continuous`, `_continuous_on_silence`, `stop_continuous`),
`tools/voice_mode.py` (`_ContinuousRecorder`), `tui_gateway/server.py` (`voice.record` method, ~L12910-12970).

## The state machine (what actually happens per cycle)

1. `voice.record {action:"start"}` → `start_continuous(on_transcript=…, on_status=…, on_silent_limit=…,
   silence_threshold=cfg, silence_duration=cfg, auto_restart=…)` → `rec.start(on_silence_stop=_continuous_on_silence)`
   → emits `voice.status: listening`.
2. Audio callback computes int16 RMS per frame; fires `_continuous_on_silence` when
   (a) speech was confirmed and RMS ≤ threshold for `silence_duration` s, or
   (b) no speech at all for `_max_wait = 15 s` ("No speech within 15s, auto-stopping").
3. `_continuous_on_silence` (daemon thread): `rec.stop()` → wav; `stop()` returns None + logs
   `Recording too quiet (peak RMS=N < 200), discarding` when the peak RMS never crossed the threshold.
   Otherwise `transcribe_recording(wav_path)` → `{"success", "transcript", "error"}`.
   - `success and text and not is_whisper_hallucination(text)` → `transcript = text`.
   - else `transcript` stays None → `_continuous_no_speech_count += 1`.
4. `transcript` present → resets counter, calls `on_transcript` (frontend `voice.transcript` → auto-submit).
5. `_continuous_no_speech_count >= _CONTINUOUS_NO_SPEECH_LIMIT` (default 3) → `_continuous_active=False`,
   `on_silent_limit()` → frontend shows "voice: no speech detected 3 times, continuous mode stopped" and
   `setVoiceEnabled(false)`. **After this the mic is closed — speech is not recorded at all.**
6. Else if `auto_restart=True`: waits for `_tts_playing` (60 s cap) + 0.3 s, `rec.start()` again,
   `on_status("listening")`. TUI gateway passed `auto_restart=False` until patched.

## The empty-transcript trap (why nothing was posted)

- Command-provider chain: `_transcribe_command_stt` logs `Transcribing <wav> via command STT provider
  '<name>'…` BEFORE running the wrapper; the completion line `Transcribed … (N chars)` is only logged on
  success. On empty transcript our `moonshine_client.py` writes `"\n"` to `{output_path}` and prints a blank
  line → `_read_command_stt_output()` sees blank file + blank stdout → `RuntimeError("Command STT provider
  wrote no output file … and produced no stdout")` → returns `{"success": False, "error": …}` with **no
  INFO log**. So a missing `Transcribed … (N chars)` line == empty or failed transcript.
- Moonshine-daemon signature: `~/.cache/moonshine-stt.log` shows
  `moonshine-stt: transcribed <bytes> in <seconds>`. A 15 s clip finishing in **0.09–0.12 s** = model emitted
  EOS immediately = the audio was silence/noise (a good 15 s clip takes ~0.36–0.48 s, generating a full
  sentence). That is the fastest way to tell "audio was empty" from "STT broke".
- Wrong leads (all verified healthy): `stt.provider` config, daemon liveness (`ping` on the socket),
  `moonshine_client.py /tmp/asr_en.wav` (should return text in ~0.5 s), socket protocol.

## Real incident timeline (2027-01-01, logs)

User restarted the TUI with `hermes --tui` + `HERMES_VOICE=1` (alias) at 00:27:34; a startup patch
auto-fired `voice.record start` 3 s later:

```
00:27:37  Voice recording started
00:27:53  Silence detected (3.5s) → stopped (16.5s, 252929 samples) → wav written
00:27:53  Transcribing … 'moonshine'            ← no "Transcribed … (N chars)" after
00:27:53  Voice recording started               ← loop re-armed
00:28:08  Silence detected (3.5s) → stopped (14.9s) → Transcribing … (no completion)
00:28:08  Voice recording started
00:28:10  stopped (2.1s) → "Recording too quiet (peak RMS=137 < 200), discarding"
          → 3rd failed cycle → no_speech_limit → voice mode OFF
00:28:51  user typed "somethin is not working correctly I spoke it seems to have recorded…"
```

The first two windows had sound above the VAD threshold (else "Silence detected" never fires) but Moonshine
transcribed them in 0.099 s / 0.098 s → empty. Net effect: three failed cycles turned voice mode off before
the user's actual utterance; anything after ~00:28:10 was not recorded. Root cause not fully proven (possible
audio-capture state after the fresh gateway start); the user was asked to retry after the instrumentation
below.

## Diagnostic patches (applied to site-packages `hermes_cli/voice.py`, lost on pip upgrade)

1. INFO logging of every continuous transcription result, inside `_continuous_on_silence` after
   `transcribe_recording`:

```python
            logger.info(
                "continuous transcribe -> success=%s text_chars=%d err=%r",
                success, len(text), err,
            )
```

2. Keep the last recording for inspection — in the `finally:` that unlinks `wav_path`:

```python
                if os.path.isfile(wav_path):
                    try:
                        import shutil as _sh
                        _sh.copy2(wav_path, "/tmp/hermes_voice_last.wav")
                    except Exception:
                        pass
                    os.unlink(wav_path)
```

3. More grace before auto-off: `_CONTINUOUS_NO_SPEECH_LIMIT = 3` → `6` (~90 s of 15 s empty cycles).

Validation: `python3.11 -c "import ast; ast.parse(open('<site>/hermes_cli/voice.py').read())"`; restart the
TUI (Python module loaded at gateway start).

## Quick triage commands

```bash
grep -E "Voice recording|Silence detected|WAV written|Transcribing|Transcribed|No speech within" ~/.hermes/logs/agent.log | tail -20
tail -20 ~/.cache/moonshine-stt.log          # "<bytes> in <secs>" → fast = empty audio
ps -eo pid,lstart,args | grep -E "hermes --tui|tui_dist/entry.js|tui_gateway.entry" | grep -v grep
python3.11 -c "import tui_gateway.server as s; print(s._voice_cfg_dict())"
```

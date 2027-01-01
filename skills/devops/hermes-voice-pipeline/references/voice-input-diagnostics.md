# "Voice isn't being heard" — input diagnostics (verified Jan 2027)

Use when the user says "I'm speaking but STT never starts / nothing is posted" and the TUI
loop looks alive. The question is always the same: **is the mic audio reaching WSL, and is
the STT actually returning text?** Work top-down; each step is cheap.

## 1. Log timeline (always first)

```bash
grep -E "Voice recording|Silence detected|WAV written|Transcrib|continuous transcribe|too quiet" \
  ~/.hermes/logs/agent.log | tail -20
```

| What you see | Meaning |
|---|---|
| `Transcribing recording_*.wav via command STT provider 'moonshine'...` then **no** `Transcribed … (N chars)` | `transcribe_audio` returned `success: False` — empty output (dropped by wake gate, OR the model produced no text) |
| `continuous transcribe -> success=False text_chars=0 err='Command STT provider wrote no output file…'` | same thing (the error text is generic for empty output) |
| `continuous transcribe -> success=True text_chars=N` | STT worked; gating/submission is the issue |
| `Recording too quiet (peak RMS=NNN < 200), discarding` | clip never reached STT (peak RMS below `voice.silence_threshold`) |
| `Silence detected (3.5s), auto-stopping` | VAD saw ≥0.3 s above threshold — **not proof of speech** (noise spikes pass 200) |

Daemon log `~/.cache/moonshine-stt.log`: `transcribed <N>B in <X>s` — **X < ~0.15 s means the
model emitted EOS immediately → audio was silence/noise, not speech** (a real utterance
takes ~0.2–0.4 s). If a size is *missing* from the daemon log entirely, the client never
reached the daemon (socket/conn problem).

## 2. STT sanity (proves the pipeline independent of the mic)

```bash
MOONSHINE_WAKE=off python3.11 ~/.hermes/scripts/moonshine_client.py /tmp/asr_en.wav /tmp/t.txt
# ping the daemon: MSPG → MSPR on /tmp/moonshine-stt-<uid>.sock
```

If a known clip transcribes fine → the daemon/STT is healthy and the problem is **audio**.
Remember `MOONSHINE_WAKE` defaults to `hey hermes`; always set `MOONSHINE_WAKE=off` when
inspecting raw transcripts (otherwise non-wake text is silently dropped → 1-byte output).

## 3. Look at the recorded audio itself

`hermes_cli/voice.py` is patched to copy the last clip to `/tmp/hermes_voice_last.wav`
before unlinking (see the continuous-loop diagnostic patches). Measure it:

```python
import av, numpy as np
c = av.open('/tmp/hermes_voice_last.wav')
a = np.concatenate([f.to_ndarray().reshape(-1) for f in c.decode(c.streams.audio[0])]).astype(np.float32)
print(len(a)/16000, np.abs(a).max(), np.sqrt((a**2).mean()))
```

Reference levels on a laptop with WSLg `RDPSource`:

- idle room noise: rms ≈ 50–90, peak ≈ 150–400
- speech that Moonshine transcribes fine: bursts with rms in the high hundreds–thousands
- suspect/undecodable audio seen: speech-band bursts at rms 250–350 / peak ~1200 — both
  Moonshine and faster-whisper `base` returned nothing **even after peak-normalising**
  → consistent with "user barely audible to the mic" or not-speech noise, not an STT bug.

Spectral flatness helps tell speech/tone from noise: FFT of a burst vs the floor —
tonal/speech-like ≈ 0.02, white-ish noise ≈ 0.17.

## 4. Live mic probe (when you can't tell if the user spoke)

`scripts/mic_probe.py` — records 40 s via sounddevice, writes `/tmp/mic_probe.wav`, prints
peak / overall RMS / RMS per 0.5 s. Start it in the background, tell the user to speak
("hey hermes, testing one two three" twice) while it runs, then analyse the wav
(0.05 s RMS envelope shows syllable modulation; 0.5 s coarse view shows where the bursts are).

## 5. Windows side (WSLg `RDPSource` follows the Windows **default capture device**)

`pactl info | grep -i 'default source'` → `RDPSource`; `pactl get-source-volume RDPSource`.
Default capture endpoint name/volume/mute need CoreAudio — `scripts/default_capture_probe.cs`
compiled with the C# compiler (no PowerShell/python on Windows, see `windows-computer-use`
conventions):

```bash
cd /mnt/c/Users/<user>/AppData/Local/Temp
/mnt/c/Windows/Microsoft.NET/Framework64/v4.0.30319/csc.exe /nologo /out:dc.exe default_capture_probe.cs
./dc.exe
# default-capture[console|multimedia|communications]: Microphone Array (Realtek(R) Audio)
# active capture endpoints: 2   (… Microphone Array …, … Steam Streaming Microphone …)
# default-capture volume=73% mute=False
```

- Friendly name = PKEY `{A45C254E-DF1C-4EFD-8020-67D146A850E0}` pid 14 via IPropertyStore;
  volume/mute = `IAudioEndpointVolume` (`5CDF2C82-841E-4546-9722-0CF74078229A`) from
  `IMMDevice.Activate`. GUIDs: MMDeviceEnumerator `BCDE0395-…`, IMMDevice `D666063F-…`,
  IMMDeviceCollection `0BD7A1BE-…`, IPropertyStore `886D8EEB-…`.
- Registry `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture\{guid}`
  lists capture endpoints (`DeviceState` 1=active); friendly name is a value *inside*
  `\Properties` (not the key's Default value — `reg query ... /v` shows it).
- Steam Streaming Microphone is often an extra active endpoint; not the default here — but
  if the default ever flips to it, `RDPSource` captures silence.

## 6. Pitfall — don't "tone test" via `sounddevice.play` while capturing in WSL

Playing a 440 Hz tone with `sd.play()` on the WSLg sink while recording saturated the capture
(rms ~17–19k, full-scale, top spectrum bins at 0/4k/8k) for the duration of playback; capture
returned to normal (~rms 67) right after `sd.wait()` + short sleep. So a simultaneous
play+record loopback test in WSL gives garbage — use the user's voice or a Windows-side test
(Voice Recorder) instead.

## 7. Wake-gate check (this box, Jan 2027)

The wake gate lives in `moonshine_client.py` (`MOONSHINE_WAKE`, default `hey hermes`):
utterance transcript must **start** with the phrase; match → phrase stripped, remainder
written; no match → empty output (dropped silently, logged only as success=False).
Quick unit check without audio:

```python
g = wake_regex()
g.match("Hey Hermes, what time is it?").end()   # remainder 'what time is it?'
```

Tested edge cases: `hey, hermes. open blender` ✓; `HERMES do this` ✗; `hey herm what's up` ✗;
`What time is it, hey hermes` ✗ (prefix only). With the gate active the continuous loop's
`_CONTINUOUS_NO_SPEECH_LIMIT` is set to `10**9` so dropped utterances never auto-disable
voice mode.

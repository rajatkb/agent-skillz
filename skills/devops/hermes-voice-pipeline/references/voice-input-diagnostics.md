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
python3.11 ~/.hermes/scripts/moonshine_client.py /tmp/asr_en.wav /tmp/t.txt
# ping the daemon: MSPG → MSPR on /tmp/moonshine-stt-<uid>.sock
```

If a known clip transcribes fine → the daemon/STT is healthy and the problem is **audio**.
(The wake gate that used to require `MOONSHINE_WAKE=off` for raw transcripts is gone — see §7.)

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

## 7. Wake gate — REMOVED (Jan 2027)

A client-side wake gate existed for one day (`MOONSHINE_WAKE` phrase list, exact + fuzzy
matching, `MATCH/MISS` log at `~/.cache/moonshine-wake-gate.log`) and was **removed at the
user's request** — `moonshine_client.py` now writes every transcript as-is. If you see
`MOONSHINE_WAKE` in old notes/commands, ignore it. Post-mortem: `references/wake-gate-triage.md`.
`_CONTINUOUS_NO_SPEECH_LIMIT` stays `10**9` so the mic never auto-offs.

## 8. Intermittent "quiet capture" (seen Jan 2027 15:16, unresolved pattern)

After a TUI restart the loop recorded fine (`Voice recording started` → `Silence detected
(3.5s)`) but every transcript came back empty (`success=False text_chars=0`, daemon
`transcribed NNNB in 0.09–0.11 s`). Everything on paper was healthy:

| check | result |
|---|---|
| `/tmp/hermes_voice_last.wav` | 16.9 s, rms 95, **flat** 0.5 s envelope (55–170 bursts), peak 2832 |
| replay the wav through the client | 1-byte output (empty) |
| faster-whisper `base` on the same wav | `". . . ."` → **two independent models hear nothing** |
| Windows `default_capture_probe.cs` | Microphone Array (Realtek) default for all 3 roles, volume 73%, mute=False |
| `pactl get-source-volume RDPSource` / mute | 100% / no |
| `pactl list source-outputs` | exactly one stream — the gateway (`ALSA plug-in [python3.11]`, 16 kHz mono) |
| RDPSource spec | s16le 1ch 44100 Hz (unchanged) |

So the audio reaching WSL during those minutes was genuinely near-silence, even though the
user was speaking — and the same setup had transcribed them minutes earlier
(`MATCH raw='Hey Dora can you hear me?'` at 15:14:45). Observed to appear after TUI restarts
twice (00:46, 15:16) and work fine after others (00:55 → all evening) — no root cause found.

Triage order that isolates the side:

1. logs → wav RMS/envelope → client replay → **whisper-base cross-check** (if *both* models
   return nothing, stop blaming the STT model or the gate; the audio really has no speech).
2. `default_capture_probe.cs` (Windows default endpoint name/volume/mute) + `pactl` source
   volume / source-output list (stray client holding the mic?).
3. **Probe-vs-gateway comparison**: start `scripts/mic_probe.py` (40 s, background), ask the
   user to speak immediately, then compare its per-0.5 s RMS with what the gateway recorded
   in the same window. Probe loud + gateway quiet ⇒ capture-stream issue; probe quiet too ⇒
   input is attenuated on the Windows/hardware side. (Remember `probe` is a standalone
   `sd.rec` at 16 kHz; both seen quiet at the same time so far.)
4. Consider Windows mic gain (`IAudioEndpointVolume` scalar, 73% here) / distance, or bump
   the WSL source gain (`pactl set-source-volume RDPSource 150%`) only as a last step —
   it amplifies noise too.

Don't edit scripts or config for this class of symptom until step 1 shows the audio itself is
fine.

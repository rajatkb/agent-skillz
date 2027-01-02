> **Historical (Jan 2027):** this client-side wake gate was **removed** the day after it shipped — the wake step added friction (name mangling, dropped utterances); `custom_stt_client.py` now submits every utterance without a wake phrase. Kept for the triage lessons below.
>
> The gate code no longer exists in `custom_stt_client.py` — `MOONSHINE_WAKE`, `wake_regex()`, `wake_gate()` and the gate log are gone (git history: agent-skillz `cbc156e`/`1426802`, removed in `bf2fc9e`). In the triage commands below, `MOONSHINE_WAKE=off` is a harmless no-op; just run `python3.11 ~/.hermes/scripts/custom_stt_client.py <wav> /tmp/out.txt` directly to replay a clip.

# Wake-word gate — implementation notes & "STT never starts" triage

Verified Jan 2027 on the reference setup (WSL2 + Hermes TUI + moonshine daemon).

## Implementation (client-side gate)

The Hermes command STT provider receives ONE complete utterance WAV per call
(`{input_path}`) and a fresh subprocess per call — there is no audio stream, so a
true audio KWS can't live in the client. The gate runs on the transcript instead,
inside `custom_stt_client.py`:

```python
def wake_regex():
    phrase = os.environ.get("MOONSHINE_WAKE", "hey hermes").strip()
    if phrase.lower() in ("", "off", "none", "-"):
        return None
    words = [w for w in re.split(r"\W+", phrase.lower()) if w]
    body = r"[\s,.;:\-!?]+".join(re.escape(w) for w in words)
    return re.compile(r"^[^\w]*" + body + r"\b[^\w]*", re.IGNORECASE)
```

after `text = text.strip()`:

```python
gate = wake_regex()
if gate is not None:
    m = gate.match(text)
    text = text[m.end():].strip() if m else ""   # match → remainder; else drop
```

- `MOONSHINE_WAKE` default `hey hermes`; empty / `off` / `none` / `-` disables.
- Empty output file → `transcribe_audio` returns `success: False`
  (`_read_command_stt_output` raises when output file + stdout are blank; the
  command-provider error path logs nothing at INFO) → the continuous loop counts
  an empty cycle and silently re-arms.
- Bare "hey hermes" alone strips to empty → dropped (a follow-up utterance needs
  the phrase again).
- Client edits are per-call (fresh subprocess) → no TUI restart.
- Because drops count as empty cycles, set `_CONTINUOUS_NO_SPEECH_LIMIT = 10**9`
  in `hermes_cli/voice.py` (site-packages; needs TUI restart to load) so the mic
  stays armed until `/voice off` / Ctrl+B. Without it voice mode auto-disables.

Unit check (no audio needed):

```python
import importlib.util
spec = importlib.util.spec_from_file_location("mc", "~/.hermes/scripts/custom_stt_client.py")
g = mc.wake_regex()
for t in ["Hey Hermes, what time is it?", "hey, hermes. open blender", "HERMES do this", "Hey Hermes"]:
    m = g.match(t); print(repr(t), "->", (t[m.end():].strip() if m else "<dropped>"))
# -> "what time is it?" / "open blender" / <dropped> / "" (bare)
```

## Proper-noun wake words get mangled — the "hey hermes" case (Jan 2027)

Observed in `~/.cache/moonshine-wake-gate.log` (raw transcripts before stripping):

| what the user said | Moonshine Streaming Small transcript | outcome |
|---|---|---|
| "hey hermes" ×2 + command | `Hey, I'm Eskenny Hamey. Okay, I'm Eskenny Hamey. Try to listen to me.` | exact gate MISS |
| "hey hermes what time is it" | `Here means what time is it` | exact gate MISS |
| "hey hermes what time is it" | `Hey Hermes what time is it?` | MATCH → `what time is it?` |
| bare "hermes" / "hey hermes" | `` (empty) | MISS |

A small local model (~123M, English-only) can't reliably spell an uncommon proper
noun → exact-prefix wake gating fails ~2/3 of the time. Don't swap the STT model
to "fix" it unless the user asks (the user explicitly said the current model size
is perfect).

### Fuzzy wake gate (`wake_gate()` in custom_stt_client.py)

1. exact phrase match (`wake_regex`) → strip & return.
2. else tokenize (`[A-Za-z']+`); if the first token is a greeting
   (`hey/hay/hi/hii/ok/okay/okey/yo`) look for a *hermes-like* token in the next
   4 words; without a greeting only accept a hermes-like first token.
   `_hermes_like(tok)`: 3–9 letters, starts `h`, contains `m`, ends `s/z/y/es/is`
   (catches Hermes, Hamey, hermis …; `Homes` false-positives, rare).
3. cut through the matched token + following punctuation; repeat up to 3× so
   repeated wake clauses ("… Hamey. Okay, … Hamey.") are stripped; the leftover
   is the command remainder.

Unit check (no audio):

```python
for t in ["Hey, I'm Eskenny Hamey. Okay, I'm Eskenny Hamey. Try to listen to me.",
          "Hey Hermes, what time is it?", "Hermes what's the weather",
          "Hey can you hear me?", "Mm-hmm. Oh, yeah, yeah. He wasn't even that big."]:
    print(mc.wake_gate(t))
# expected: (True,"Try to listen to me") / (True,"what time is it?") /
#           (True,"what's the weather") / (False,…) / (False,…)
```

### Gate logging (diagnosis)

After gating (default on; `MOONSHINE_WAKE_LOG=0` disables):

```python
lf.write(f"{time.strftime('%m-%d %H:%M:%S')} {outcome} raw={raw_text!r}\n")  # ~/.cache/moonshine-wake-gate.log
```

`raw=` is the transcript BEFORE stripping → "wake word not picked up" triage is
just `tail ~/.cache/moonshine-wake-gate.log`. Real working line:
`01-01 00:59:45 MATCH raw='Hey Hermes what time is it?'`.

### Wake-word choice with small STT models

- Prefer **common-word phrases** — "hey computer", "hey robot", "hey python",
  "hey rocket", "hey jarvis" — over rare names like Hermes.
- Calibrate empirically: `MOONSHINE_WAKE` is per-utterance (no restart) — set a
  candidate, say it twice, read the gate log, pick the one transcribed
  identically every time.

## Verified runs (Jan 2027)

| input | env | result |
|---|---|---|
| 15.1 s sample (transcript starts "Mm-hmm. Oh, yeah…") | default | output 1 byte → dropped |
| same clip | `MOONSHINE_WAKE="Mm-hmm"` | matched, stripped → 183-char remainder |
| same clip | `MOONSHINE_WAKE=off` | full 191-char text |
| same clip via `transcribe_audio()` | default | `success False` |

## Triage: "I'm speaking but STT never starts / nothing appears"

Order matters (cheapest first; do NOT touch code before steps 1–2):

1. **Loop log** — `grep -E "Voice recording|Silence detected|Transcribed|continuous transcribe|too quiet|WAV written" ~/.hermes/logs/agent.log | tail -12`
   - `Transcribing … via command STT provider 'custom_stt'…` with NO following
     `Transcribed … (N chars)` = empty transcript.
   - `continuous transcribe -> success=False text_chars=0 err='Command STT provider wrote no output file…'`
     is the patched INFO line for the same thing.
   - Daemon log `~/.cache/custom-stt.log`: `transcribed NNNB in 0.08 s` —
     immediate EOS (fast = model generated almost no tokens). A 5–20 s speech
     clip normally takes 0.2–0.4 s.
2. **Audio** — `/tmp/hermes_voice_last.wav` (diagnostic copy kept before unlink).
   RMS with `av` + numpy (int16 scale):
   - room noise here ≈ 50–90 RMS, noise peaks ~400
   - real speech peaks in the thousands
   - A "speech" clip at peak ~489 / avg ~112 is noise. Replay it with
     `MOONSHINE_WAKE=off python3.11 ~/.hermes/scripts/custom_stt_client.py /tmp/hermes_voice_last.wav /tmp/x.txt`
     and read `/tmp/x.txt` — if empty, the STT heard nothing.
   - Check `/tmp/hermes_voice/` timestamps vs the log timeline for the exact clip.
3. **Daemon/STT sanity** — known-good clip:
   `MOONSHINE_WAKE=off python3.11 ~/.hermes/scripts/custom_stt_client.py /tmp/asr_en.wav /tmp/s.txt`
   → "Mm-hmm. Oh, yeah, yeah…" in ~0.4 s. Socket ping `b"CSPG"` → `b"CSPR"`.
4. **Gate regex** — the unit check above on sample strings.
5. **Verdict** — if 2 shows noise, it's Windows capture (input device, mute,
   headset, mic privacy). Don't change Hermes. Also remember the recorder drops
   clips with peak RMS < 200 ("Recording too quiet … discarding") before STT.

Mic probe (proves whether speech reaches the mic at all):
`python3 ~/.hermes/skills/devops/hermes-voice-mode/scripts/mic_probe.py 40` run in
the background, ask the user to talk during the window, inspect the printed
peak / RMS envelope.

## Other causes seen on the same box

- `No speech within 15s, auto-stopping` = `_max_wait` elapsed before speech was
  confirmed (quiet/noisy room); with the huge limit the loop just re-arms.
- Config values in force verified with
  `python3 -c "import tui_gateway.server as s; print(s._voice_cfg_dict())"`.
- Loop stuck in "transcribing" with no result line after a manual stop:
  check the daemon log for the clip size — if missing, the client never reached
  the daemon (socket/daemon state), not a gate problem.

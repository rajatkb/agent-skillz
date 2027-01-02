# Custom STT daemon — wiring, backends & measurements (Jan 2027)

**Status: ACTIVE on the reference machine** — `stt.provider: custom_stt` in `~/.hermes/config.yaml`,
provider command `env CUSTOM_STT_BACKEND=tinyasr python3.11 ~/.hermes/scripts/custom_stt_client.py
{input_path} {output_path}` → a **client-spawned warm daemon** over a Unix socket.

Two backends behind the same socket protocol:

- **`tinyasr` (default since Jan 2027)** — Telegram's TinyASR int4 Zipformer (`TelegramMessenger/TinyASR`,
  Apache-2.0, PyPI `tinyasr 0.3.0` bindings by yshalsager), model pack `en-es-it-pt` (30.7 MiB gz,
  75 languages across 38 packs), served by `tinyasr_worker.py` under a **py3.12 runtime**.
- **`moonshine`** — `moonshine-ai/moonshine-streaming-small` (140M params, MIT, English-only) loaded
  in-process via transformers, fp32 on CUDA (the original Dec 2026 backend).

faster-whisper (`local`) stays as the configured fallback (`hermes config set stt.provider local`).

## Files

- `~/.hermes/scripts/custom_stt_client.py` — **stdlib-only** (socket/struct/subprocess, ~30 ms
  start). Argv `<input_audio> <output_txt>`. Connects to `/tmp/custom-stt-<uid>.sock`; if absent
  → spawns the daemon detached (`start_new_session=True`, stdin DEVNULL, stdout/stderr →
  `~/.cache/custom-stt.log`) and polls for the socket up to 120 s. **Reads the audio file and sends
  its raw bytes** (`b"CSRQ" + uint32 LE len + bytes`), parses the binary reply, writes `text + "\n"`
  to the output path and prints it. Passes `CUSTOM_STT_IDLE_TIMEOUT` (or legacy
  `MOONSHINE_IDLE_TIMEOUT`) through as `--idle-timeout`. Inherits its env to the daemon, so
  `env CUSTOM_STT_BACKEND=tinyasr` on the Hermes provider command picks the backend.
- `~/.hermes/scripts/custom_stt_server.py` — daemon (py3.11). `--backend tinyasr|moonshine`
  (default `$CUSTOM_STT_BACKEND` or `tinyasr`). `AF_UNIX` socket (0600), sequential handler,
  **binary wire protocol (no JSON)**:
  - request `b"CSRQ" + uint32 LE payload_len + raw audio file bytes`
  - reply `b"CSRS" + uint8 status (0=ok, 1=error) + uint32 LE text_len + utf-8 text`
  - ping `b"CSPG"` → `b"CSPR"`
  Logs `custom-stt: backend=<b> ...` at start and `custom-stt: transcribed <N>B in <s>s` per request.
  Accept loop `settimeout(15)`; if `time.time() - last > idle_timeout` (default **1800 s = 30 min**)
  → logs `idle timeout, exiting`, unlinks socket, exits (granularity ≈ up to 15 s after threshold).
  If another live daemon owns the socket it exits (`already running`).
  - *tinyasr backend*: spawns `tinyasr_worker.py` once (`--tinyasr-model`, `--tinyasr-threads`,
    `--tinyasr-python`; worker load logged, ~0.3–0.5 s). No torch import at all.
  - *moonshine backend*: `if not os.environ.get("CUDA_VISIBLE_DEVICES"): os.environ["CUDA_VISIBLE_DEVICES"]="0"`
    **before** importing torch; loads `AutoProcessor` + `MoonshineStreamingForConditionalGeneration`
    fp32 on CUDA; warmup `generate(max_length=8)` on 1 s of silence; per-clip `trim_silence()` then
    decode with PyAV in memory (`av.open(io.BytesIO(data))` → 16 kHz mono float32);
    `max_length = max(8, int(seq_lens * 6.5 / sr))` (model-card anti-hallucination factor).
- `~/.hermes/scripts/tinyasr_worker.py` — py3.12 worker: `Model(pack, threads)` loaded once;
  reads `[uint32 len][audio bytes]` frames on stdin (writes bytes to a temp file, calls
  `model.transcribe(path, language=...)`), returns `[b"T"|b"E"][uint32 len][utf-8]` on stdout
  after an initial `b"R"` ready frame carrying load seconds. `subprocess` env strips `PYTHONPATH`.
- `~/.hermes/scripts/custom_stt.py` — one-shot Moonshine wrapper (no daemon; debugging fallback).
- Model cache: `~/.cache/tinyasr/<sha256>.gz` (pack + silero VAD + tinylid, ~33 MB for en pack);
  moonshine in HF hub cache `models--moonshine-ai--moonshine-streaming-small`.

## Runtime setup (py3.12 for TinyASR)

```bash
# asdf Python 3.12.0 runtime (the wheel is cp312-abi3 / requires_python >= 3.12)
env -u PYTHONPATH python3.12 -m pip install --only-binary=:all: tinyasr   # pulls av 19.2.0
# smoke test (model pack downloads on first use):
env -u PYTHONPATH python3.12 -c "from tinyasr import Model; m=Model('en-es-it-pt', threads=4); print(m.languages)"
```

- The wheel **embeds the compiled Rust engine** (`tinyasr/_native.abi3.so`) — no Rust/cargo toolchain needed.
- **`env -u PYTHONPATH` is mandatory**: this box exports a 3.11 site-packages PYTHONPATH that breaks
  py3.12 pip (`module 'pkgutil' has no attribute 'ImpImporter'`). The worker spawn strips PYTHONPATH too.
- py3.12 has no numpy — do not add numpy imports to the worker (it uses stdlib + the wheel's `av`).
- TinyASR API: `Model(pack, threads=N, offline=False)`; `model.transcribe(path, language='en')` →
  `Result.text` (with punctuation/capitalization) + word timestamps; `model.stream(language='en')` →
  `Stream.push(pcm_bytes)` accepts raw s16le 16 kHz mono, returns `Partial` / `Commit` / `Language`
  events. It has a trained **end-of-turn head**: in a pause where the speaker goes on, the partial's
  last word carries `...`; a complete sentence emits `Commit` right after the pause (verified on a
  two-clause clip with a 0.8 s pause). This is the hook for semantic endpointing (not wired into the
  Hermes recorder — current VAD approach accepted by user).

## Config (all via `hermes config set`; deep dotted keys create nested dicts)

```yaml
stt:
  provider: custom_stt
  language: en
  providers:
    custom_stt:
      type: command
      command: env CUSTOM_STT_BACKEND=tinyasr python3.11 ~/.hermes/scripts/custom_stt_client.py {input_path} {output_path}
      language: en
      timeout: 120
```

- Dispatch: `stt.provider: custom_stt` → `_transcribe_command_stt` renders the template, runs it,
  reads the transcript from the temp `{output_path}` (falls back to stdout).
- Config reload is automatic: `load_config` cache keyed on `(path, mtime_ns, size)`.
- **Naming history**: the files were `custom_stt_server.py` / `custom_stt_client.py` / `moonshine_stt.py`
  and the provider key `moonshine` until Jan 2027; renamed when TinyASR became the default backend.
  Protocol magic bytes changed `CSRQ/CSRS/CSPG/CSPR` → `CSRQ/CSRS/CSPG/CSPR`; socket path
  `/tmp/moonshine-stt-<uid>.sock` → `/tmp/custom-stt-<uid>.sock`; log
  `~/.cache/custom-stt.log` → `~/.cache/custom-stt.log`.

## Env knobs

| Var | Default | Used by |
|---|---|---|
| `CUSTOM_STT_BACKEND` | `tinyasr` | server (`--backend`) |
| `CUSTOM_STT_TINYASR_MODEL` | `en-es-it-pt` | worker `--model` |
| `CUSTOM_STT_TINYASR_THREADS` | `4` | worker `--threads` |
| `CUSTOM_STT_TINYASR_PYTHON` | `/home/<user>/.asdf/installs/python/3.12.0/bin/python3` | server spawn |
| `CUSTOM_STT_LANGUAGE` | `en` | worker transcribe language |
| `CUSTOM_STT_MODEL` / `MOONSHINE_MODEL` | `moonshine-ai/moonshine-streaming-small` | moonshine backend |
| `CUSTOM_STT_DEVICE` / `MOONSHINE_DEVICE` | `auto` | moonshine backend |
| `CUSTOM_STT_IDLE_TIMEOUT` / `MOONSHINE_IDLE_TIMEOUT` | `1800` s | client passes to daemon |
| `MOONSHINE_*` legacy names | fallbacks | all of the above |

## Benchmark — TinyASR vs Moonshine (Jan 2027)

FLEURS en dev, 30 clips, 277.5 s audio, all clips peak-normalized before feeding both backends.
Same clips to both daemons (via the real socket protocol / worker protocol); WER vs gold transcripts.

| | TinyASR int4, CPU 4 thr | Moonshine streaming-small fp32 GPU |
|---|---|---|
| Cold load | 0.4–0.5 s | 9–12 s (+ ~8 s torch import) |
| Median latency | 79 ms | 182 ms |
| p90 latency | 138–219 ms | 279–301 ms |
| RTF | ~100× | ~49× |
| RSS | ~95 MB | ~1.9–2.0 GB |
| Mean WER | 9.8% | 24.6% |

Notes:
- Moonshine's WER is dominated by **truncation/empty failures** on longer clips (several 10–15 s
  clips returned "Thank you." or half sentences) in the daemon's direct-generate path.
- TinyASR fails on very quiet recordings: FLEURS dev has clips with peak ≈ 0.004–0.014 (-37 to
  -45 dBFS); TinyASR's Silero VAD ignores them (empty/partial transcript). Peak-normalizing input
  fixes it; normal mic speech sits far above this.
- Harness + results: `~/tmp/stt_bench/bench.py`, `~/tmp/stt_bench/results.json` (machine-local).

## Measured timings (live voice turns, agent.log)

- tinyasr backend: silence-detect → transcript-ready **0.05–0.25 s**; daemon per-clip
  `transcribed NB in 0.01–0.11 s`; cold daemon start incl. worker load **~0.4–0.6 s**.
- older moonshine runs: 0.21–0.37 s stop→transcript; cold spawn 8.1 s (load 2.6 s + warmup 1.7 s);
  warm call 0.40–0.43 s end-to-end (RTF ≈ 0.026, ~38× realtime) on a 15.1 s clip.
- Hermes overhead after transcript: transcript → turn context ~11 ms; turn context → API request
  open ~40 ms. **Perceived end-of-speech lag = `voice.silence_duration` + ~0.25 s** (≈ 2.8 s at
  the current 2.5 s VAD); after that the LLM's time-to-first-token (~4–5 s on a 124k-token
  history) dominates.
- Idle-exit verified: `CUSTOM_STT_IDLE_TIMEOUT=3 python3.11 custom_stt_client.py clip.wav out.txt`
  → log `idle timeout, exiting` / `exited`, socket gone, no process left.

## Verification (through Hermes, not just the wrapper)

```bash
python3.11 -c "from tools.transcription_tools import transcribe_audio, _load_stt_config, _get_provider; \
print(_get_provider(_load_stt_config())); print(transcribe_audio('/tmp/asr_en.wav'))"
# → custom_stt / success: True / correct transcript
```

Daemon ping: `python3 -c "import socket; s=socket.socket(socket.AF_UNIX); s.connect('/tmp/custom-stt-%d.sock'%__import__('os').getuid()); s.sendall(b'CSPG'); print(s.recv(4))"` → `b'CSPR'`.

## Pitfalls

- **`CUDA_VISIBLE_DEVICES` is set to "" in this WSL shell** → `os.environ.setdefault(...,"0")` is a
  no-op; torch reports `cuda: False` and runs on CPU silently. Set it when falsy before importing torch.
- **fp16 on CUDA fails** in transformers 5.26: `expected mat1 and mat2 to have the same dtype,
  but got: float != c10::Half` (MoonshineStreaming embedder). Run fp32 on CUDA.
- **`with conn:` closes the socket before `sendall`** → empty reply. Close after sending; use
  `str(e) or repr(e)` in error payloads.
- **Unpack length fields with `struct.unpack("<I", recv_exact(conn, 4))`** — `(n,) = recv_exact(...)`
  raises ValueError and closes mid-transfer → client sees `Broken pipe`.
- **py3.12 pip needs `env -u PYTHONPATH`** (the 3.11 PYTHONPATH poisons it); the daemon strips
  PYTHONPATH when spawning the worker.
- **`tinyasr` has no `python -m tinyasr`**; use the console script or the Python API.
- **pkill/pgrep self-match**: `pkill -f custom_stt_server` inside a `bash -c` containing that string
  kills the wrapper (exit -15). Use `pkill -f '[c]ustom_stt_server.py'`.
- **Switching backend while a daemon is alive**: the socket answers with the already-loaded backend;
  kill the daemon (above) and the next client call respawns with the env on the provider command.
- **Moonshine empty-transcript quirk**: clips opening with seconds of silence return EOS immediately;
  the server's `trim_silence()` (moonshine path only) crops to the speech ±0.3 s.
- **TinyASR quiet-audio drop**: peak below ~-37 dBFS → VAD ignores speech → empty/partial text;
  peak-normalize test clips.
- Use HF id `moonshine-ai/moonshine-streaming-small` (the card's `usefulsensors/...` path is stale).
- Don't edit site-packages `tools/transcription_tools.py` — the command-provider path needs no
  Hermes code changes.
- Revert to old provider: `hermes config set stt.provider local` (faster-whisper). Switch backends:
  change `CUSTOM_STT_BACKEND=moonshine` in the provider command. Moonshine variants:
  `CUSTOM_STT_MODEL=moonshine-ai/moonshine-streaming-tiny` (34M) / `-medium` (245M);
  `CUSTOM_STT_DEVICE=cpu` forces CPU.

# Moonshine Streaming STT provider — wired, daemonized & verified (Dec 2026)

**Status: ACTIVE on the reference machine** — `stt.provider: moonshine` in `~/.hermes/config.yaml`,
model `moonshine-ai/moonshine-streaming-small` (123M params, MIT, English-only), served by a
**client-spawned warm daemon** over a Unix socket. faster-whisper (`local`) stays as fallback.

## Why this model

Motivation: faster-whisper `base` accuracy "not good"; wanted something more recent,
better-performing, small. Moonshine Streaming = streaming encoder (sliding-window attention,
80 ms lookahead), card WER: small 2.49 LibriSpeech-clean / 6.78 other; tiny (34M) 4.49 / 12.09.
Shortlist when re-evaluating (Dec 2026 HF data):
`CohereLabs/cohere-transcribe-2.0-nano` 456M Apache-2.0 (4.97 avg Open ASR Leaderboard),
`nvidia/parakeet-tdt-0.6b-v3` 627M CC-BY-4.0 (Libri clean 1.93),
`Qwen/Qwen3-ASR-0.6B` 938M Apache-2.0 (Libri 2.11 / 4.55), `distil-whisper/distil-small.en` 166M MIT.
Full sweep: `local-voice-ai-stack` → `references/small-stt-tts-models-dec-2026.md`.

## Files

- `~/.hermes/scripts/moonshine_client.py` — **stdlib-only** (socket/struct/subprocess, ~30 ms start).
  Argv `<input_audio> <output_txt>`. Connects to `/tmp/moonshine-stt-<uid>.sock`; if absent →
  spawns the daemon detached (`start_new_session=True`, stdin DEVNULL, stdout/stderr → `~/.cache/moonshine-stt.log`)
  and polls for the socket up to 120 s. **Reads the audio file and sends its raw bytes**
  (`b"MSRQ" + uint32 LE len + bytes`), parses the binary reply, writes `text + "\n"` to output path and prints it.
- `~/.hermes/scripts/moonshine_server.py` — daemon.
  - Env fix (WSL): `if not os.environ.get("CUDA_VISIBLE_DEVICES"): os.environ["CUDA_VISIBLE_DEVICES"]="0"`
    **before** importing torch (the shell exports an EMPTY `CUDA_VISIBLE_DEVICES` here, so
    `setdefault` does nothing and you silently land on CPU).
  - Loads processor + model once, **fp32 on cuda** (fp16 fails, see pitfalls), then a warmup
    `generate(max_length=8)` on 1 s of silence so the first real call doesn't pay CUDA init.
  - `AF_UNIX` socket (0600), sequential handler, **binary wire protocol (no JSON)**:
    request `b"MSRQ" + uint32 LE payload_len + raw audio file bytes`; reply
    `b"MSRS" + uint8 status (0=ok, 1=error) + uint32 LE text_len + utf-8 text`;
    ping `b"MSPG"` → `b"MSPR"`. Server decodes the bytes in memory
    (`av.open(io.BytesIO(data))` → 16 kHz mono float32) — no temp file, no path on the wire.
    Logs `transcribed <N>B in <s>s` per request.
  - Accept loop `settimeout(15)`; if `time.time() - last > idle_timeout` (arg `--idle-timeout`,
    default **1800 s = 30 min**) → logs `idle timeout, exiting`, unlinks socket, exits.
    Exit granularity ≈ up to 15 s after the threshold.
  - If another live daemon owns the socket, it exits immediately (`already running`).
  - Env knobs: `MOONSHINE_IDLE_TIMEOUT` (client passes `--idle-timeout` when set),
    `MOONSHINE_MODEL` (default `moonshine-ai/moonshine-streaming-small`; tiny 34M / medium 245M),
    `MOONSHINE_DEVICE` (`auto|cpu|cuda`).
- `~/.hermes/scripts/moonshine_stt.py` — old one-shot wrapper (fallback; keep for debugging
  one call without a daemon).
- Decode: **PyAV** (`av` 18 in Hermes env; soundfile/torchaudio/ffmpeg NOT installed there) →
  float32 mono 16 kHz.
- Model classes: `AutoProcessor` + `MoonshineStreamingForConditionalGeneration` (transformers
  5.26.0 in Hermes env; v1 class `MoonshineForConditionalGeneration` also present).
- Anti-hallucination cap (model card): `max_length = max(8, int((seq_lens * (6.5 / sr)).max().item()))`
  where `seq_lens` = attention-mask sum, `sr` = feature extractor sampling rate.

## Config (all via `hermes config set`; deep dotted keys create nested dicts)

```yaml
stt:
  provider: moonshine
  language: en
  providers:
    moonshine:
      type: command
      command: python3.11 ~/.hermes/scripts/moonshine_client.py {input_path} {output_path}
      language: en
      timeout: 120
```

- Dispatch: `stt.provider: moonshine` (explicit unknown name returned as-is) →
  `_transcribe_command_stt` renders the template, runs it, reads the transcript from the temp
  `{output_path}` (falls back to stdout).
- Config reload is automatic: `load_config` cache keyed on `(path, mtime_ns, size)`.

## Measured timings (15.1 s test clip, RTX 5070 Ti fp32)

| Path | Wall time |
|---|---|
| One-shot wrapper (per clip) | ~10–12 s — fixed ≈5.2 s (torch import 1.0, transformers 2.1, processor 1.6, model load 0.37, av/numpy 0.1) + CPU generate ≈2.1 s |
| Daemon cold call (spawn + load 2.6 s + warmup 1.7 s) | **8.1 s** (once per session) |
| Daemon warm call | **0.40–0.43 s** (RTF ≈ 0.026, ~38× realtime); binary-protocol re-measure: 0.405 s, server-side 0.36–0.37 s |
| Through Hermes `transcribe_audio` (warm) | **0.51–0.53 s**; 4 s simulated recording (16 kHz mono wav) 0.42 s |
| Live voice turn (Ctrl+B, 3.2 s recording) | **0.27 s** stop→transcript (server-side 0.24 s); agent.log: `Transcribing … via command STT provider 'moonshine'` then `Transcribed … (29 chars)` |
| GPU warm `generate` only | 0.37–0.39 s |

Idle-exit verified: `MOONSHINE_IDLE_TIMEOUT=3 python3.11 moonshine_client.py clip.wav out.txt`
→ log `idle timeout, exiting` / `exited`, socket gone, no process left.

## Verification (through Hermes, not just the wrapper)

```bash
python3.11 -c "from tools.transcription_tools import transcribe_audio, _load_stt_config, _get_provider; \
print(_get_provider(_load_stt_config())); print(transcribe_audio('/tmp/asr_en.wav'))"
# → moonshine / success: True / correct transcript
```

Test clip source: `https://qianwen-res.oss-cn-beijing.aliyuncs.com/Qwen3-ASR-Repo/asr_en.wav`
(2,172,458 B → 15.1 s after 16 kHz mono resample). Model cached at
`~/.cache/huggingface/hub/models--moonshine-ai--moonshine-streaming-small`.

## Pitfalls

- **`CUDA_VISIBLE_DEVICES` is set to "" in this WSL shell** → `os.environ.setdefault(...,"0")`
  is a no-op; torch reports `cuda: False` and everything runs on CPU silently. Check
  `echo "CVD=[$CUDA_VISIBLE_DEVICES]"`; assign explicitly if empty.
- **fp16 on CUDA fails** in transformers 5.26: `expected mat1 and mat2 to have the same dtype,
  but got: float != c10::Half` inside the MoonshineStreaming embedder. Run fp32 on CUDA
  (fast enough: 0.37 s / 15 s clip) or cast `input_values` to half too.
- **`with conn:` in the socket handler closes the socket before `sendall`** → client receives an
  empty reply. Close after sending. Also send `str(e) or repr(e)` (empty exceptions otherwise
  surface as `daemon error: None`).
- **Unpack length fields with `struct.unpack("<I", recv_exact(conn, 4))`, not tuple-unpacking
  the bytes** — `(n,) = recv_exact(conn, 4)` raises `ValueError: too many values to unpack`,
  the handler errors and closes while the client is still sending the 2 MB payload → client sees
  `[Errno 32] Broken pipe`. Same class of bug as above; check both when a "broken pipe" appears.
- Preference: **no JSON for audio-data transport** — raw bytes in a `struct`-packed
  length-prefixed frame (see wire protocol above); JSON was only ever used for the initial
  path-string design and was replaced at the user's request.
- Use HF id `moonshine-ai/moonshine-streaming-small`; the card's `usefulsensors/...` path is
  stale (401/old org) — `moonshine-ai` downloads and works with `AutoProcessor`.
- `processor.tokenizer.decode(...)`: use `getattr(processor, "tokenizer", processor)` to be safe
  across transformers versions.
- Don't edit site-packages `tools/transcription_tools.py` — the command-provider path needs no
  Hermes code changes.
- Revert: `hermes config set stt.provider local` → faster-whisper `base` (leave wrapper + config
  block in place). Variant models: `MOONSHINE_MODEL=...-streaming-tiny` (34M, faster) / `-medium`
  (245M); `MOONSHINE_DEVICE=cpu` forces CPU (~2.1 s per 15 s clip). English-only family.

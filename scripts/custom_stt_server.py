#!/usr/bin/env python3
"""Custom STT daemon: loads the model once, serves transcriptions over a Unix socket.

Backends:
  tinyasr  (default) TinyASR int4 via the py3.12 tinyasr wheel in a worker subprocess
  moonshine          Moonshine Streaming Small via transformers (py3.11, fp32, GPU)

Binary wire protocol (no JSON):
  request  : b"CSRQ" + uint32 LE payload_len + <raw audio file bytes>
  response : b"CSRS" + uint8 status (0=ok, 1=error) + uint32 LE text_len + <utf-8 text>
  ping     : b"CSPG"  ->  b"CSPR"

Started lazily by custom_stt_client.py; self-exits after --idle-timeout seconds
of no requests (default 1800 = 30 min).
"""
import argparse
import io
import os
import socket
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_MOONSHINE_MODEL = "moonshine-ai/moonshine-streaming-small"
DEFAULT_TINYASR_MODEL = "en-es-it-pt"
DEFAULT_TINYASR_PYTHON = "/home/<user>/.asdf/installs/python/3.12.0/bin/python3"
SR = 16000

MAGIC_REQ = b"CSRQ"
MAGIC_RESP = b"CSRS"
MAGIC_PING = b"CSPG"
MAGIC_PONG = b"CSPR"
REQ_HDR = struct.Struct("<4sI")       # magic + payload_len
RESP_HDR = struct.Struct("<4sBI")     # magic + status + text_len


def default_socket_path() -> str:
    return f"/tmp/custom-stt-{os.getuid()}.sock"


def env(name: str, legacy: str, default: str) -> str:
    return os.environ.get(name) or os.environ.get(legacy) or default


def recv_exact(conn: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("peer closed connection")
        buf += chunk
    return bytes(buf)


def load_audio_bytes(data: bytes, target_sr: int = SR):
    """Decode raw audio file bytes to float32 mono @ target_sr (PyAV)."""
    import numpy as np
    import av

    container = av.open(io.BytesIO(data))
    stream = container.streams.audio[0]
    resampler = av.AudioResampler(format="flt", layout="mono", rate=target_sr)
    chunks = []
    for frame in container.decode(stream):
        for rf in resampler.resample(frame):
            chunks.append(rf.to_ndarray().reshape(-1))
    try:
        for rf in resampler.resample(None):
            chunks.append(rf.to_ndarray().reshape(-1))
    except Exception:
        pass
    if not chunks:
        raise RuntimeError("no audio decoded")
    return np.concatenate(chunks).astype(np.float32)


def trim_silence(audio, sr: int = SR):
    """Trim leading/trailing near-silence before the model sees the clip.

    Moonshine Streaming returns an EMPTY transcript when the clip opens with a
    long stretch of silence/noise (verified: an 8.9 s clip whose speech starts
    at 4 s -> '' ; the 4 s crop around the speech -> correct text).  Crop to
    [first 20 ms frame above threshold - 0.3 s, last above + 0.3 s].
    """
    import numpy as np

    if audio.size == 0:
        return audio
    n = int(sr * 0.02)
    if audio.size < n:
        return audio
    frames = audio[: (audio.size // n) * n].reshape(-1, n)
    rms = np.sqrt((frames ** 2).mean(axis=1))
    floor = float(np.median(rms))
    thr = max(0.005, floor * 3.0)  # 0.005 float ≈ 164 on the int16 RMS scale
    idx = np.where(rms > thr)[0]
    if idx.size == 0:
        return audio
    pad = int(0.3 * sr)
    start = max(0, int(idx[0]) * n - pad)
    end = min(audio.size, (int(idx[-1]) + 1) * n + pad)
    return audio[start:end]


def already_running(path: str) -> bool:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(1)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


class TinyASRBackend:
    """TinyASR via tinyasr_worker.py running under the py3.12 runtime."""

    def __init__(self, model: str, threads: int, python: str):
        env_clean = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
        t0 = time.time()
        self.proc = subprocess.Popen(
            [python, os.path.join(HERE, "tinyasr_worker.py"), "--model", model, "--threads", str(threads)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env=env_clean,
        )
        kind = self.proc.stdout.read(1)
        if kind != b"R":
            raise RuntimeError("tinyasr worker failed to start")
        (n,) = struct.unpack("<I", self._read_exact(4))
        worker_load = self._read_exact(n).decode()
        print(
            f"custom-stt: backend=tinyasr model={model} threads={threads} "
            f"worker load {worker_load}s (wall {time.time()-t0:.2f}s)",
            flush=True,
        )

    def _read_exact(self, n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = self.proc.stdout.read(n - len(buf))
            if not chunk:
                raise ConnectionError("tinyasr worker closed")
            buf += chunk
        return bytes(buf)

    def transcribe(self, data: bytes) -> str:
        self.proc.stdin.write(struct.pack("<I", len(data)) + data)
        self.proc.stdin.flush()
        kind = self.proc.stdout.read(1)
        if not kind:
            raise ConnectionError("tinyasr worker closed")
        (n,) = struct.unpack("<I", self._read_exact(4))
        payload = self._read_exact(n).decode("utf-8", errors="replace")
        if kind != b"T":
            raise RuntimeError(payload)
        return payload

    def close(self) -> None:
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            self.proc.kill()


class MoonshineBackend:
    """Moonshine Streaming Small via transformers (in-process, py3.11)."""

    def __init__(self, model: str, device_pref: str):
        # WSL quirk: CUDA is only visible when CUDA_VISIBLE_DEVICES is non-empty.
        if not os.environ.get("CUDA_VISIBLE_DEVICES"):
            os.environ["CUDA_VISIBLE_DEVICES"] = "0"
        import numpy as np
        import torch
        from transformers import AutoProcessor, MoonshineStreamingForConditionalGeneration

        device = "cpu"
        if device_pref.lower() != "cpu" and torch.cuda.is_available():
            device = "cuda"

        t0 = time.time()
        self.processor = AutoProcessor.from_pretrained(model)
        self.model = MoonshineStreamingForConditionalGeneration.from_pretrained(
            model, torch_dtype=torch.float32
        ).to(device).eval()
        self.torch = torch
        self.device = device
        print(f"custom-stt: backend=moonshine model={model} loaded in {time.time()-t0:.2f}s device={device}", flush=True)

        # Warm-up pass so the first real request doesn't pay CUDA/kernel init.
        t0 = time.time()
        try:
            warm = self.processor(np.zeros(SR, dtype=np.float32), return_tensors="pt", sampling_rate=SR)
            warm = {k: v.to(device) for k, v in warm.items() if hasattr(v, "to")}
            with torch.inference_mode():
                self.model.generate(**warm, max_length=8)
            if device == "cuda":
                torch.cuda.synchronize()
            print(f"custom-stt: warmup {time.time()-t0:.2f}s", flush=True)
        except Exception as e:
            print(f"custom-stt: warmup skipped ({e})", flush=True)

    def transcribe(self, data: bytes) -> str:
        torch = self.torch
        audio = trim_silence(load_audio_bytes(data))
        inputs = self.processor(audio, return_tensors="pt", sampling_rate=SR)
        inputs = {k: v.to(self.device) if hasattr(v, "to") else v for k, v in inputs.items()}
        seq_lens = inputs["attention_mask"].sum(dim=-1) if "attention_mask" in inputs else torch.tensor([len(audio)])
        max_length = max(8, int((seq_lens * (6.5 / SR)).max().item()))
        with torch.inference_mode():
            ids = self.model.generate(**inputs, max_length=max_length)
        return self.processor.tokenizer.decode(ids[0], skip_special_tokens=True).strip()

    def close(self) -> None:
        pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--idle-timeout", type=float, default=1800.0)
    ap.add_argument("--backend", default=os.environ.get("CUSTOM_STT_BACKEND", "tinyasr"))
    ap.add_argument("--model", default=env("CUSTOM_STT_MODEL", "MOONSHINE_MODEL", DEFAULT_MOONSHINE_MODEL))
    ap.add_argument("--device", default=env("CUSTOM_STT_DEVICE", "MOONSHINE_DEVICE", "auto"))
    ap.add_argument("--tinyasr-model", default=env("CUSTOM_STT_TINYASR_MODEL", "", DEFAULT_TINYASR_MODEL))
    ap.add_argument("--tinyasr-threads", type=int, default=int(env("CUSTOM_STT_TINYASR_THREADS", "", "4")))
    ap.add_argument("--tinyasr-python", default=env("CUSTOM_STT_TINYASR_PYTHON", "", DEFAULT_TINYASR_PYTHON))
    ap.add_argument("--socket", default=default_socket_path())
    args = ap.parse_args()

    if os.path.exists(args.socket):
        if already_running(args.socket):
            print("custom-stt: already running", flush=True)
            return 0
        try:
            os.unlink(args.socket)
        except OSError:
            pass

    backend = args.backend.lower()
    if backend == "tinyasr":
        engine = TinyASRBackend(args.tinyasr_model, args.tinyasr_threads, args.tinyasr_python)
    elif backend == "moonshine":
        engine = MoonshineBackend(args.model, args.device)
    else:
        print(f"custom-stt: unknown backend {backend!r}", file=sys.stderr, flush=True)
        return 2

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(args.socket)
    os.chmod(args.socket, 0o600)
    srv.listen(4)
    srv.settimeout(15)
    last = time.time()
    print(f"custom-stt: listening on {args.socket} (idle-timeout {args.idle_timeout:g}s)", flush=True)

    def send_response(conn: socket.socket, status: int, text: str) -> None:
        payload = text.encode("utf-8")
        conn.sendall(RESP_HDR.pack(MAGIC_RESP, status, len(payload)) + payload)

    try:
        while True:
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                if time.time() - last > args.idle_timeout:
                    print("custom-stt: idle timeout, exiting", flush=True)
                    break
                continue
            last = time.time()
            try:
                conn.settimeout(600)
                magic = recv_exact(conn, 4)
                if magic == MAGIC_PING:
                    conn.sendall(MAGIC_PONG)
                elif magic == MAGIC_REQ:
                    (payload_len,) = struct.unpack("<I", recv_exact(conn, 4))
                    if payload_len > 200 * 1024 * 1024:
                        raise RuntimeError(f"payload too large: {payload_len}")
                    data = recv_exact(conn, payload_len)
                    t0 = time.time()
                    text = engine.transcribe(data)
                    print(f"custom-stt: transcribed {len(data)}B in {time.time()-t0:.3f}s", flush=True)
                    send_response(conn, 0, text)
                else:
                    raise RuntimeError(f"bad magic {magic!r}")
            except Exception as e:
                try:
                    send_response(conn, 1, f"{type(e).__name__}: {e}")
                except Exception:
                    pass
            finally:
                try:
                    conn.close()
                except Exception:
                    pass
            last = time.time()
    finally:
        try:
            engine.close()
        except Exception:
            pass
        try:
            srv.close()
        except Exception:
            pass
        try:
            os.unlink(args.socket)
        except OSError:
            pass
        print("custom-stt: exited", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())

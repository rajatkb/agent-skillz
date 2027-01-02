#!/usr/bin/env python3
"""TinyASR worker (runs under Python 3.12 runtime; the tinyasr wheel needs >=3.12).

Loads the TinyASR model once and serves transcriptions over stdin/stdout so the
py3.11 custom_stt_server.py daemon can keep one model in memory.

Framing:
  stdin  request : uint32 LE audio_len + <raw audio file bytes>
  stdout ready   : b"R" + uint32 LE len + <utf-8 load seconds>
  stdout result  : b"T" or b"E" (error) + uint32 LE len + <utf-8 payload>
"""
import argparse
import os
import struct
import sys
import tempfile
import time

DEFAULT_MODEL = "en-es-it-pt"


def recv_exact(stream, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            raise EOFError("parent closed stdin")
        buf += chunk
    return bytes(buf)


def send_frame(out, kind: bytes, payload: str) -> None:
    data = payload.encode("utf-8")
    out.write(kind + struct.pack("<I", len(data)) + data)
    out.flush()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=os.environ.get("CUSTOM_STT_TINYASR_MODEL", DEFAULT_MODEL))
    ap.add_argument("--threads", type=int, default=int(os.environ.get("CUSTOM_STT_TINYASR_THREADS", "4")))
    ap.add_argument("--language", default=os.environ.get("CUSTOM_STT_LANGUAGE", "en"))
    args = ap.parse_args()

    from tinyasr import Model

    t0 = time.time()
    model = Model(args.model, threads=args.threads)
    load_s = time.time() - t0
    send_frame(sys.stdout.buffer, b"R", f"{load_s:.3f}")

    while True:
        try:
            (n,) = struct.unpack("<I", recv_exact(sys.stdin.buffer, 4))
        except (EOFError, BrokenPipeError):
            break
        data = recv_exact(sys.stdin.buffer, n)
        try:
            with tempfile.NamedTemporaryFile(suffix=".audio") as f:
                f.write(data)
                f.flush()
                result = model.transcribe(f.name, language=args.language)
            send_frame(sys.stdout.buffer, b"T", result.text)
        except Exception as e:  # keep the worker alive on per-clip errors
            send_frame(sys.stdout.buffer, b"E", f"{type(e).__name__}: {e}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

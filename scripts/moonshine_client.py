#!/usr/bin/env python3
"""Stdlib-only client for the Moonshine STT daemon (binary protocol, no JSON).

Hermes calls this per utterance:  moonshine_client.py <input_audio> <output_txt>
- Connects to the daemon socket; if absent, spawns moonshine_server.py (detached)
  and waits for it to become ready.
- Sends the raw audio file bytes as: b"MSRQ" + uint32 LE length + bytes
- Receives: b"MSRS" + uint8 status + uint32 LE length + utf-8 text
- Writes text to <output_txt> and stdout.
"""
import os
import re
import socket
import struct
import subprocess
import sys
import time

SOCKET_PATH = f"/tmp/moonshine-stt-{os.getuid()}.sock"
HERE = os.path.dirname(os.path.abspath(__file__))
SERVER_SCRIPT = os.path.join(HERE, "moonshine_server.py")
LOG_PATH = os.path.expanduser("~/.cache/moonshine-stt.log")

REQ_HDR = struct.Struct("<4sI")
RESP_HDR = struct.Struct("<4sBI")
MAGIC_REQ = b"MSRQ"
MAGIC_RESP = b"MSRS"


def wake_regex():
    """Wake-word gate: the utterance must START with this phrase.

    Env MOONSHINE_WAKE — phrase (default "hey hermes"); empty/"off"/"none"/"-"
    disables the gate. Separators between words are flexible (spaces, commas,
    punctuation) and leading/trailing punctuation is tolerated.
    Returns a compiled regex or None when disabled.
    """
    phrase = os.environ.get("MOONSHINE_WAKE", "hey hermes").strip()
    if phrase.lower() in ("", "off", "none", "-"):
        return None
    words = [w for w in re.split(r"\W+", phrase.lower()) if w]
    if not words:
        return None
    body = r"[\s,.;:\-!?]+".join(re.escape(w) for w in words)
    return re.compile(r"^[^\w]*" + body + r"\b[^\w]*", re.IGNORECASE)


def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(600)
    try:
        s.connect(SOCKET_PATH)
        return s
    except OSError:
        s.close()
        return None


def spawn_daemon():
    os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
    log = open(LOG_PATH, "ab")
    cmd = [sys.executable, SERVER_SCRIPT]
    if os.environ.get("MOONSHINE_IDLE_TIMEOUT"):
        cmd += ["--idle-timeout", os.environ["MOONSHINE_IDLE_TIMEOUT"]]
    subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=log,
        stderr=log,
        start_new_session=True,
        close_fds=True,
    )
    log.close()


def recv_exact(s: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("daemon closed connection")
        buf += chunk
    return bytes(buf)


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: moonshine_client.py <input_audio> <output_txt>", file=sys.stderr)
        return 2
    input_path = os.path.abspath(sys.argv[1])
    output_path = sys.argv[2]

    try:
        with open(input_path, "rb") as f:
            audio_bytes = f.read()
    except OSError as e:
        print(f"moonshine_client: cannot read {input_path}: {e}", file=sys.stderr)
        return 1

    s = connect()
    if s is None:
        spawn_daemon()
        deadline = time.time() + 120
        while True:
            time.sleep(0.15)
            s = connect()
            if s is not None:
                break
            if time.time() > deadline:
                print("moonshine_client: daemon did not become ready in time", file=sys.stderr)
                return 1

    try:
        s.sendall(REQ_HDR.pack(MAGIC_REQ, len(audio_bytes)) + audio_bytes)
        magic, status, text_len = RESP_HDR.unpack(recv_exact(s, RESP_HDR.size))
        payload = recv_exact(s, text_len) if text_len else b""
    except Exception as e:
        print(f"moonshine_client: socket error: {e}", file=sys.stderr)
        return 1
    finally:
        try:
            s.close()
        except Exception:
            pass

    if magic != MAGIC_RESP:
        print(f"moonshine_client: bad response magic {magic!r}", file=sys.stderr)
        return 1
    text = payload.decode("utf-8", errors="replace")
    if status != 0:
        print(f"moonshine_client: daemon error: {text}", file=sys.stderr)
        return 1

    text = text.strip()
    gate = wake_regex()
    if gate is not None:
        m = gate.match(text)
        if m:
            # wake phrase present at the start → submit only the remainder
            text = text[m.end():].strip()
        else:
            # no wake phrase → drop the utterance (empty output = "no speech")
            text = ""
    with open(output_path, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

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


DEFAULT_WAKE = (
    "hey computer, hey robot, hey python, hey jarvis, hey rocket, "
    "hey atlas, hey nova, hey dora, hey hermes"
)


def wake_phrases():
    """Wake phrases, from env MOONSHINE_WAKE (comma-separated).

    Default = the curated list above. Empty / "off" / "none" / "-" disables
    the gate.
    """
    raw = os.environ.get("MOONSHINE_WAKE", DEFAULT_WAKE).strip()
    if raw.lower() in ("", "off", "none", "-"):
        return []
    return [p.strip() for p in raw.split(",") if p.strip()]


def _phrase_regex(phrase):
    """Exact match: phrase at the utterance start, flexible separators."""
    words = [w for w in re.split(r"\W+", phrase.lower()) if w]
    if not words:
        return None
    body = r"[\s,.;:\-!?]+".join(re.escape(w) for w in words)
    return re.compile(r"^[^\w]*" + body + r"\b[^\w]*", re.IGNORECASE)


_GREET = {"hey", "hay", "hi", "hii", "ok", "okay", "okey", "yo"}
_PUNCT = " .,!?:;-—–…\"'()[]"


def _hermes_like(tok):
    t = tok.lower().strip("'")
    return (3 <= len(t) <= 9 and t.startswith("h") and "m" in t
            and t.endswith(("s", "z", "y", "es", "is")))


def _name_like(tok, name):
    """Fuzzy: does the transcriber's word sound like the wake name?"""
    import difflib
    t = tok.lower().strip("'")
    if t == name:
        return True
    if name == "hermes" and _hermes_like(t):
        return True
    if len(name) >= 4 and len(t) >= 3 and t[0] == name[0]:
        if difflib.SequenceMatcher(None, t, name).ratio() >= 0.82:
            return True
    return False


def wake_gate(text):
    """Return (matched, remainder).

    1) exact match of any configured phrase at the start, else
    2) fuzzy: optional greeting ("hey", "ok", "okay", ...) + a word that
       sounds like any wake name within the next 4 words (or a wake-like
       first word). Repeated leading wake clauses are stripped in a loop.
    """
    phrases = wake_phrases()
    for p in phrases:
        rx = _phrase_regex(p)
        if rx is not None:
            m = rx.match(text)
            if m:
                return True, text[m.end():].strip()

    names = []
    for p in phrases:
        ws = [w for w in re.split(r"\W+", p.lower()) if w]
        if ws:
            names.append(ws[-1])
    if not names:
        return False, text

    out = text
    matched = False
    for _ in range(3):
        toks = [(mm.group(0), mm.start(), mm.end()) for mm in re.finditer(r"[A-Za-z']+", out)]
        if not toks:
            break
        if toks[0][0].lower() in _GREET:
            cands = range(1, min(len(toks), 5))
        else:
            cands = range(0, 1)
        found = None
        for j in cands:
            if any(_name_like(toks[j][0], n) for n in names):
                found = j
                break
        if found is None:
            break
        out = out[toks[found][2]:].lstrip(_PUNCT)
        matched = True
    if matched:
        return True, out.strip(_PUNCT)
    return False, text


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
    raw_text = text
    gate_on = bool(wake_phrases())
    if gate_on:
        matched, remainder = wake_gate(text)
        if matched:
            text = remainder
            outcome = "MATCH"
        else:
            outcome = "MISS"
            text = ""
        try:
            if os.environ.get("MOONSHINE_WAKE_LOG", "1") != "0":
                with open(os.path.expanduser("~/.cache/moonshine-wake-gate.log"), "a", encoding="utf-8") as lf:
                    lf.write(f"{time.strftime('%m-%d %H:%M:%S')} {outcome} raw={raw_text!r}\n")
        except Exception:
            pass
    with open(output_path, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

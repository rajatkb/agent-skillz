#!/usr/bin/env python3
"""Record N seconds from the default input device and report RMS levels.

Answers one question: does the user's voice reach the mic at all?
Run in the BACKGROUND, then ask the user to talk during the window
(e.g. "hey hermes, testing one two three"), and read the output:

  peak 489 overall_rms 112
  rms/0.5s: [70, 100, 117, ...]

Reference levels (int16 scale): room noise ~50-90, noise peaks ~400,
real speech peaks in the thousands.  If the envelope stays flat and the
peak is a few hundred, the problem is Windows-side capture (input device,
mute, headset, mic privacy) — not Hermes/STT.

Usage: python3 mic_probe.py [seconds=40] [wav_path=/tmp/mic_probe.wav]
Requires sounddevice + numpy (present in the Hermes python env).
"""
import sys
import wave

import numpy as np
import sounddevice as sd

SR = 16000


def main() -> int:
    dur = int(float(sys.argv[1])) if len(sys.argv) > 1 else 40
    out = sys.argv[2] if len(sys.argv) > 2 else "/tmp/mic_probe.wav"
    a = sd.rec(int(dur * SR), samplerate=SR, channels=1, dtype="int16")
    sd.wait()
    a = a.astype(np.int16).reshape(-1)
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(a.tobytes())
    f = a.astype(np.float32)
    win = int(SR * 0.5)
    rms = [int(np.sqrt((f[i:i + win] ** 2).mean())) for i in range(0, len(f) - win, win)]
    print("wav:", out)
    print("peak", int(np.abs(f).max()), "overall_rms", int(np.sqrt((f ** 2).mean())))
    print("rms/0.5s:", rms)
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Hermes STT command-provider wrapper (one-shot, no daemon): Moonshine Streaming via transformers.

Usage: custom_stt.py <input_audio> <output_txt> [model_id]

Env:
  CUSTOM_STT_MODEL   HF model id (default: moonshine-ai/moonshine-streaming-small)
  CUSTOM_STT_DEVICE  auto | cpu | cuda   (default: auto)
"""
import os
import sys

os.environ.setdefault("CUDA_VISIBLE_DEVICES", "0")  # WSL: GPU visible only with this set

import numpy as np


def load_audio(path: str, target_sr: int = 16000) -> np.ndarray:
    """Decode any audio file to float32 mono @ target_sr (via PyAV)."""
    import av

    container = av.open(path)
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
        raise RuntimeError(f"no audio decoded from {path}")
    return np.concatenate(chunks).astype(np.float32)


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: custom_stt.py <input_audio> <output_txt> [model_id]", file=sys.stderr)
        return 2

    input_path, output_path = sys.argv[1], sys.argv[2]
    model_id = os.environ.get("CUSTOM_STT_MODEL") or os.environ.get("MOONSHINE_MODEL") or (
        sys.argv[3] if len(sys.argv) > 3 else "moonshine-ai/moonshine-streaming-small"
    )
    device_pref = (os.environ.get("CUSTOM_STT_DEVICE") or os.environ.get("MOONSHINE_DEVICE", "auto")).lower()

    audio = load_audio(input_path)

    import torch
    from transformers import AutoProcessor, MoonshineStreamingForConditionalGeneration

    device = "cpu"
    if device_pref != "cpu" and torch.cuda.is_available():
        device = "cuda"
    dtype = torch.float16 if device == "cuda" else torch.float32

    processor = AutoProcessor.from_pretrained(model_id)
    model = MoonshineStreamingForConditionalGeneration.from_pretrained(model_id, torch_dtype=dtype)
    model.to(device).eval()

    inputs = processor(
        audio,
        return_tensors="pt",
        sampling_rate=processor.feature_extractor.sampling_rate,
    )
    inputs = {k: v.to(device) for k, v in inputs.items()}

    # Limit output length: token_limit_factor = 6.5 / sampling_rate (model card)
    sr = processor.feature_extractor.sampling_rate
    if "attention_mask" in inputs:
        seq_lens = inputs["attention_mask"].sum(dim=-1)
    else:
        seq_lens = torch.tensor([len(audio)])
    max_length = max(8, int((seq_lens * (6.5 / sr)).max().item()))

    with torch.no_grad():
        generated_ids = model.generate(**inputs, max_length=max_length)

    # find the right decode entry point across transformers versions
    tok = getattr(processor, "tokenizer", processor)
    text = tok.decode(generated_ids[0], skip_special_tokens=True).strip()

    with open(output_path, "w", encoding="utf-8") as f:
        f.write(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

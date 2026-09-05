#!/usr/bin/env python3
"""Speak text through a local Piper/VITS voice via sherpa-onnx.

The one job: text in, WAV out, all offline. Used by Aliya for languages Apple has no voice
for at all (the first: Malayalam — Apple's entire TTS catalog has no ml-IN).

Usage: aliya-tts.py MODEL_DIR OUT_WAV TEXT
MODEL_DIR must hold exactly one .onnx model, its tokens.txt, and espeak-ng-data/.
"""
import glob
import os
import struct
import sys
import wave

import sherpa_onnx

model_dir, out_path, text = sys.argv[1], sys.argv[2], sys.argv[3]
onnx = glob.glob(os.path.join(model_dir, "*.onnx"))[0]

config = sherpa_onnx.OfflineTtsConfig(
    model=sherpa_onnx.OfflineTtsModelConfig(
        vits=sherpa_onnx.OfflineTtsVitsModelConfig(
            model=onnx,
            tokens=os.path.join(model_dir, "tokens.txt"),
            data_dir=os.path.join(model_dir, "espeak-ng-data"),
        ),
        num_threads=4,
    )
)
tts = sherpa_onnx.OfflineTts(config)
audio = tts.generate(text)

with wave.open(out_path, "w") as f:
    f.setnchannels(1)
    f.setsampwidth(2)
    f.setframerate(audio.sample_rate)
    f.writeframes(
        b"".join(
            struct.pack("<h", int(max(-1.0, min(1.0, s)) * 32767))
            for s in audio.samples
        )
    )

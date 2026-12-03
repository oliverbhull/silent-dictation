"""Read token timing from the installed local Conomo model."""
import json
import math
from pathlib import Path
import re
import sys
import wave


def word_spans(tokens, times, duration):
    if len(tokens) != len(times) or sorted(times) != list(times):
        return []
    if any(not math.isfinite(time) or time < 0 for time in times):
        return []

    spans = []
    pieces = []
    start = last = 0.0
    at_boundary = False

    def finish(boundary):
        if pieces:
            # A decoder timestamp is a token emission time. Estimate the tail
            # from the next boundary, capped to avoid including long pauses.
            end = min(duration, max(last + 0.04, min(last + 0.16, boundary)))
            if end > start:
                spans.append(dict(word="".join(pieces), start=start, end=end))
            pieces.clear()

    for token, time in zip(tokens, times):
        if token.startswith("<") and token.endswith(">"):
            if token not in {"<cap>", "<upp>", "<mix>"}:
                at_boundary = True
            continue
        for part in re.findall(r"\s+|\S+", token.replace("▁", " ")):
            if part.isspace():
                at_boundary = True
            else:
                if at_boundary:
                    finish(time)
                    at_boundary = False
                if not pieces:
                    start = time
                pieces.append(part)
                last = time
    finish(duration)
    return spans


def main():
    runtime, model, recording = map(Path, sys.argv[1:])
    sys.path.insert(0, str(runtime / "runtime"))
    import numpy as np
    import sherpa_onnx
    from worker import SAMPLE_RATE, check_model, restore_voicea_text

    with wave.open(str(recording)) as audio:
        if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (SAMPLE_RATE, 1, 2):
            raise ValueError("Conomo requires 16 kHz mono PCM.")
        duration = audio.getnframes() / SAMPLE_RATE
        if not 0.12 <= duration <= 12.1:
            raise ValueError("Recording is outside the training time limit.")
        samples = np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2").astype(np.float32) / 32768

    check_model(model, json.loads((runtime / "VERSIONS").read_text(encoding="utf-8")))
    recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
        **{name: str(model / "onnx" / f"{name}.onnx") for name in ("encoder", "decoder", "joiner")},
        tokens=str(model / "tokens.txt"), num_threads=4,
        decoding_method="modified_beam_search", max_active_paths=4,
    )
    stream = recognizer.create_stream()
    if np.any(samples):
        if samples.size < SAMPLE_RATE:
            samples = np.pad(samples, (0, SAMPLE_RATE - samples.size))
        stream.accept_waveform(SAMPLE_RATE, samples)
        recognizer.decode_stream(stream)
        result = stream.result
        text = restore_voicea_text(result.tokens)
        words = word_spans(result.tokens, result.timestamps, duration)
    else:
        text, words = "", []
    print("FINAL:" + json.dumps(dict(processedText=text, words=words), allow_nan=False))


if __name__ == "__main__":
    main()

"""Transcribe a 16 kHz local WAV with Memo Agent's installed Whistle runtime."""

import inspect
import json
import os
from pathlib import Path
import sys

os.environ["CACTUS_TELEMETRY"] = "0"
library = Path(sys.prefix) / "libcactus.dylib"
if library.is_file():
    os.environ["CACTUS_LIB_PATH"] = str(library)

from cactus import Whistle

model = Whistle(weights=sys.argv[1])
if len(sys.argv) >= 3:
    timed = len(sys.argv) == 4 and sys.argv[3] == "--words"
    options = {"word_timestamps": True} if timed and "word_timestamps" in inspect.signature(model.transcribe).parameters else {}
    result = model.transcribe(sys.argv[2], **options)
else:
    result = {"ready": True}
print(json.dumps(result, ensure_ascii=False), flush=True)

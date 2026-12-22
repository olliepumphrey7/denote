"""Transcribe local WAV files using one resident Cohere model."""

import contextlib
import json
import os
from pathlib import Path
import sys


def main():
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    output = sys.stdout

    with contextlib.redirect_stdout(sys.stderr):
        from mlx_audio.stt import load

        model = load(Path(sys.argv[1]))
        for request in sys.stdin:
            try:
                audio = json.loads(request)
                result = model.generate(
                    audio, language="auto", transcript_mode="clean", word_timestamps=False
                )
                response = {"text": result.text}
            except Exception as error:
                response = {"error": str(error)}
            print(json.dumps(response), file=output, flush=True)


if __name__ == "__main__":
    main()

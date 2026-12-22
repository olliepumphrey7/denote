#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo "Cohere transcription requires an Apple silicon Mac." >&2
  exit 1
fi

if ! command -v uv >/dev/null; then
  echo "Install uv from https://docs.astral.sh/uv/getting-started/installation/ and rerun this script." >&2
  exit 1
fi

runtime="$HOME/.local/share/denote/transcription"
mkdir -p "$runtime"
uv venv --allow-existing --python 3.12 "$runtime/venv"
uv pip install --link-mode copy --python "$runtime/venv/bin/python" 'mlx-audio==0.6.13' 'huggingface-hub[hf_xet]'

export HF_HUB_DISABLE_TELEMETRY=1
export HF_HUB_DISABLE_IMPLICIT_TOKEN=1
"$runtime/venv/bin/python" - "$runtime" <<'PY'
from pathlib import Path
from tempfile import NamedTemporaryFile
import sys

from huggingface_hub import snapshot_download

runtime = Path(sys.argv[1])
model = Path(snapshot_download(
    "mlx-community/cohere-transcribe-2.0-8bit",
    revision="062c60e1cbad7fdb2591235b569fb8ba6b709f8b",
))
if (model / "model.safetensors").stat().st_size != 2_567_665_059:
    raise RuntimeError("The Cohere weight file did not download completely")

with NamedTemporaryFile(mode="w", dir=runtime, delete=False, encoding="utf-8") as pointer:
    pointer.write(f"{model}\n")
Path(pointer.name).replace(runtime / "model-path")
print("Cohere Transcribe 2 Large is ready for Denote.")
PY

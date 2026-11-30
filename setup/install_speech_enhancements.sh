#!/bin/bash
# Local speech models only; no API account or paid service is required.
set -euo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"
PY="$PROJ/.venv/bin/python"
"$PY" -m pip install 'opencc-python-reimplemented==0.1.7'
mkdir -p "$PROJ/models/speech"
download() {
  local name="$1" url="$2"
  if [ ! -s "$PROJ/models/speech/$name" ]; then
    curl --fail --location --retry 2 --connect-timeout 20 --max-time 300 \
      "$url" -o "$PROJ/models/speech/$name.part"
    mv "$PROJ/models/speech/$name.part" "$PROJ/models/speech/$name"
  fi
}
download silero_vad.onnx https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx
download gtcrn_simple.onnx https://github.com/k2-fsa/sherpa-onnx/releases/download/speech-enhancement-models/gtcrn_simple.onnx
if [ "${1:-}" = "--whisper" ]; then
  "$PY" -m pip install 'mlx-whisper==0.4.3'
  "$PY" - "$PROJ/models/whisper-turbo" <<'PY'
import sys
from huggingface_hub import snapshot_download
snapshot_download("mlx-community/whisper-large-v3-turbo", local_dir=sys.argv[1],
                  allow_patterns=["config.json", "*.safetensors", "*.npz"])
PY
fi
printf '\nLocal speech models installed.\n'

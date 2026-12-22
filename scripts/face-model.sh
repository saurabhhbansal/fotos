#!/bin/bash
# Puts the face models for People in App/Models: FaceIdentity.mlpackage (GhostFaceNet) and FaceEmbedding.mlpackage
# (SFace, the fallback). Cached by the workflows; built when missing. One that cannot be fetched or converted does
# not stop the other: the app uses the best one it finds. Fails only when there is none at all.
set -uo pipefail
cd "$(dirname "$0")/.."
NEW=App/Models/FaceIdentity.mlpackage
OLD=App/Models/FaceEmbedding.mlpackage
if [ -d "$NEW" ] && [ -d "$OLD" ]; then echo "face models present"; exit 0; fi
python3 -m venv .face-venv &&
  .face-venv/bin/pip install -q "torch==2.5.1" "coremltools==8.3.0" "onnx==1.17.0" "onnx2torch==1.5.15" "numpy==1.26.4" "h5py==3.12.1" pillow ||
  echo "::warning::face model tools not installed"
mkdir -p App/Models
build() {   # <kind> <package>
  [ -d "$2" ] && return 0
  if .face-venv/bin/python scripts/face-model.py build-model "$1"; then
    rm -rf "$2" && cp -R "build-model/$(basename "$2")" "$2"
  else
    echo "::warning::face model $1 not built"
  fi
}
build ghostface "$NEW"
build sface "$OLD"
[ -d "$NEW" ] || [ -d "$OLD" ]

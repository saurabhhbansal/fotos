#!/bin/bash
# Puts App/Models/DepthAnything.mlpackage in place (depth of a photo for spatial scenes).
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -d App/Models/DepthAnything.mlpackage ]; then echo "depth model present"; exit 0; fi
python3 -m venv .depth-venv
. .depth-venv/bin/activate
pip install -q "huggingface_hub==0.26.5"
python3 scripts/depth-model.py App/Models
deactivate

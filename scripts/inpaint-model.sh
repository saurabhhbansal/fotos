#!/bin/bash
# Puts App/Models/CleanUp.mlpackage in place (Clean Up on the iPhone: LaMa, Apache-2.0). Cached by the workflows.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -d App/Models/CleanUp.mlpackage ]; then echo "clean up model present"; exit 0; fi
python3 -m venv .inpaint-venv
.inpaint-venv/bin/pip install -q "torch==2.7.0" "coremltools==9.0" "numpy<3" pillow
.inpaint-venv/bin/python scripts/inpaint-model.py build-inpaint
mkdir -p App/Models
cp -R build-inpaint/CleanUp.mlpackage App/Models/
rm -rf build-inpaint

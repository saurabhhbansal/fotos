"""Fetches Depth Anything V2 Small as Apple converted it to Core ML (apple/coreml-depth-anything-v2-small on Hugging
Face, Apache-2.0, 19 MB): it estimates how far away everything in a photo is, on the iPhone, for spatial scenes.
Usage: python3 scripts/depth-model.py <dest dir>"""
import os, shutil, sys
from huggingface_hub import snapshot_download

REPO = "apple/coreml-depth-anything-v2-small"
REVISION = "cfef6f6f2a70783dedc0bfae40cecbc2052285d3"
PACKAGE = "DepthAnythingV2SmallF16P6.mlpackage"

dest = sys.argv[1] if len(sys.argv) > 1 else "App/Models"
local = snapshot_download(REPO, revision=REVISION, allow_patterns=[f"{PACKAGE}/*", f"{PACKAGE}/**"])
src, out = os.path.join(local, PACKAGE), os.path.join(dest, "DepthAnything.mlpackage")
if not os.path.exists(os.path.join(src, "Manifest.json")):
    sys.exit(f"{PACKAGE} is not in {REPO}")
os.makedirs(dest, exist_ok=True)
shutil.rmtree(out, ignore_errors=True)
shutil.copytree(src, out)
size = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(out) for f in fs)
print(f"DepthAnything.mlpackage: {size / 1e6:.1f} MB")

# Which model should search pictures by sentence?

A full test of the newest picture search models on public photos, so that the owner can choose one for the iPhone app (issue #282).
Nothing here is part of the app, and nothing of it goes to `main`. Branch: `claude/search-model-test`.

## Where it stands

`results/` holds one file for each finished model and test set. What is missing there is still to run: `python3 todo.py` lists it.

## Going on from here

1. Write into `jobs.json` what to run and push it to this branch. That alone starts the workflow *Search model test* on GitHub's Linux machines (no Mac build starts):
   `{"discover": false, "limit": 0, "test": [{"model": "pe-s", "sets": "coco words xm"}], "speed": ["pe-s"]}`
   `test` scores a model on complete sets, `speed` converts it to Core ML and measures it on a Mac, `limit` above 0 is a quick try on so many photos that stores nothing.
2. Every job puts its scores on this branch by itself (commits with `[skip ci]`), so fetch before the next push.
3. `python3 compare.py` puts everything side by side in `results/summary.md`.

On a computer of one's own: `python data.py photos coco words xm && python run.py pe-s photos coco words xm` (needs torch, torchvision, open_clip_torch, transformers, sentence-transformers, onnxruntime).

## The test

- **COCO** (`coco`): the 5,000 test photos of Karpathy's split with 25,000 captions, as papers report it. Also its 80 kinds of objects as searches of one or two words.
- **Crossmodal-3600** (`xm`): 3,600 photos from around the world with captions in English, Hindi, Bengali, Telugu, German, Spanish, French and Japanese.
- **Short searches** (`words`): 184 searches as people type them into a photo app, over 13,999 photos of Open Images V7 whose labels people have checked. Made by `make_queries.py` before any model ran.
- Vectors are rounded to 8 bits as the app stores them. The app's two cut-off numbers are set on one half of the photos and scored on the other.
- A model that ends in `-w8` is the same one with its weights rounded to 8 bits, as in the app's file.

No photos and no model weights are in this folder.

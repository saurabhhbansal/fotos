"""Runs one model on the complete test sets and writes results/<model>.<set>.json.
Usage: run.py <model> <photo folder> <set> [<set> …]      LIMIT=200 for a quick try (writes nothing)

Scores, all with the vectors as the app keeps them (length 1, rounded to 8 bits), and for the captions also unrounded:
  t2i / i2t  share of captions whose photo is among the first 1, 5, 10; and of photos with one of their captions there
  ranks      place of the right photo for every caption: 1-9, a = 10, x = later. Lets compare.py compare two models caption by caption
  words      average precision of each short search, with the app's words in front ("a photo of dog") and bare ("dog")"""
import json, os, sys, time
import numpy as np, torch
from PIL import Image, ImageFile
import data, models
Image.MAX_IMAGE_PIXELS = None; ImageFile.LOAD_TRUNCATED_IMAGES = True
LIMIT = int(os.environ.get("LIMIT", 0))


class Photos(torch.utils.data.Dataset):
    def __init__(s, files, pre): s.files, s.pre = files, pre
    def __len__(s): return len(s.files)
    def __getitem__(s, i):
        with Image.open(s.files[i]) as im: return s.pre(im.convert("RGB"))


def unit(a): a = np.asarray(a, "f8"); return (a / np.linalg.norm(a, axis=1, keepdims=True)).astype("f4")


def packed(a):
    """What CLIPEncoder.pack keeps: one scale per photo and one byte per number"""
    s = np.abs(a).max(1, keepdims=True) / 127
    return (np.clip(np.rint(a / s), -127, 127) * s).astype("f4")


def embed_photos(m, files, size):
    out, t = [], time.time()
    if m.pre is None:
        for i in range(0, len(files), 32):
            out.append(m.image([Image.open(f).convert("RGB") for f in files[i:i + 32]]).float().numpy())
            if i % 640 == 0: print(" ", i, "photos", round(time.time() - t), "s", flush=True)
    else:
        for n, x in enumerate(torch.utils.data.DataLoader(Photos(files, m.pre), batch_size=size, num_workers=2, multiprocessing_context="fork")):
            out.append(m.image(x).float().numpy())
            if n % 40 == 0: print(" ", n * size, "photos", round(time.time() - t), "s", flush=True)
    return unit(np.concatenate(out))


def embed_texts(m, s):
    order = sorted(range(len(s)), key=lambda i: len(s[i])); out = [None] * len(s)
    for i in range(0, len(s), 64):
        k = order[i:i + 64]
        for a, v in zip(k, m.text([s[j] for j in k]).float().numpy()): out[a] = v
    return unit(np.stack(out))


def recall(im, tx, right):
    """-> place of the right photo for each text; best place of a right text for each photo"""
    right = np.asarray(right); a = np.empty(len(right), int); b = np.full(len(im), 10 ** 6)
    for i in range(0, len(tx), 2000):
        s = tx[i:i + 2000] @ im.T; own = s[np.arange(len(s)), right[i:i + 2000]]
        a[i:i + 2000] = (s > own[:, None]).sum(1) + 1
    for i in range(0, len(im), 1000):
        s = im[i:i + 1000] @ tx.T
        mine = right[None] == np.arange(i, i + len(s))[:, None]
        best = np.where(mine, s, -9).max(1); b[i:i + 1000] = (s > best[:, None]).sum(1) + 1
    return a, b


def share(r): return [round(float((r <= k).mean() * 100), 2) for k in (1, 5, 10)]
def letters(r): return "".join("x" if x > 10 else "a" if x == 10 else str(x) for x in r)


def precision(score, yes):
    """Average precision; photos with equal scores count as in the worst order"""
    o = np.lexsort((yes, -score)); y = yes[o]
    return float((np.cumsum(y)[y] / (np.flatnonzero(y) + 1)).mean()) if y.any() else None


def rule(s, yes, no, low, window):
    """The app's rule: a photo is shown if it is above `low` and not more than `window` below the best one. -> F1 on checked photos"""
    cut = max(low, s.max() - window); hit = s >= cut
    tp, fp, fn = (hit & yes).sum(), (hit & no).sum(), (~hit & yes).sum()
    return 2 * tp / max(2 * tp + fp + fn, 1)


def cutoff(im, tx, qs):
    """Sets the app's two numbers on the even photos, then scores them on the odd ones, which had no part in it"""
    half = np.arange(len(im)) % 2
    def parts(h):
        out = []
        for t, q in zip(tx, qs):
            y, n = np.zeros(len(im), bool), np.zeros(len(im), bool); y[q["yes"]] = True
            if "no" in q: n[q["no"]] = True
            else: n = ~y                       # COCO: every photo was looked at for all 80 objects
            k = half == h
            if y[k].any() and n[k].any(): out.append((im[k] @ t, y[k], n[k]))
        return out
    tune, test = parts(0), parts(1)
    allscores = np.concatenate([s[y] for s, y, _ in tune])
    lows = np.quantile(allscores, np.linspace(0, .8, 25)); spread = float(np.std(np.concatenate([s for s, _, _ in tune])))
    best = max(((np.mean([rule(*p, l, w) for p in tune]), l, w) for l in lows for w in np.linspace(1, 8, 15) * spread), key=lambda x: x[0])
    f = [rule(*p, best[1], best[2]) for p in test]
    return {"low": round(float(best[1]), 4), "window": round(float(best[2]), 4), "f1_tuned_on": round(float(best[0] * 100), 2),
            "f1": round(float(np.mean(f) * 100), 2), "today": round(float(np.mean([rule(*p, .16, .07) for p in test]) * 100), 2), "f1_each": [round(float(x * 100), 1) for x in f]}


if __name__ == "__main__":
    key, folder, sets = sys.argv[1], sys.argv[2], sys.argv[3:]
    torch.set_num_threads(os.cpu_count())
    with torch.inference_mode():
        t0 = time.time(); m = models.load(key)
        print(key, "loaded", round(time.time() - t0), "s;", m.params, m.size, m.notes, flush=True)
        for st in sets:
            files, caps, queries = data.SETS[st](folder)
            if LIMIT: files = files[:LIMIT]
            t = time.time(); im = embed_photos(m, files, 16); ti = time.time() - t
            im8 = packed(im); dim = im.shape[1]
            r = {"model": key, "set": st, "photos": len(files), "dimensions": dim, "parameters": {"pictures": m.params[0], "sentences": m.params[1]},
                 "picture_size": m.size, "preparation": m.notes, "versions": {p: __import__(p).__version__ for p in ("torch", "numpy")}, "captions": {}}
            for l, (s, g) in caps.items():
                if LIMIT: k = [i for i, x in enumerate(g) if x < LIMIT]; s, g = [s[i] for i in k], [g[i] for i in k]
                tx = embed_texts(m, s)
                a, b = recall(im, tx, g); a8, b8 = recall(im8, tx, g)
                r["captions"][l] = {"texts": len(s), "t2i": share(a), "i2t": share(b), "t2i_8bit": share(a8), "i2t_8bit": share(b8),
                                    "ranks_t2i_8bit": letters(a8) if l in ("cap", "en", "hi") else None, "ranks_i2t_8bit": letters(b8) if l in ("cap", "en") else None}
                print(key, st, l, "t2i", share(a), "i2t", share(b), "8 bit", share(a8), share(b8), flush=True)
            if queries:
                qs = [q["q"] for q in queries]; n = len(files)
                if LIMIT: queries = [{k: [i for i in v if i < n] if k in ("yes", "no") else v for k, v in q.items()} for q in queries]
                r["words"] = {"searches": qs}
                for how, pre in (("app", m.prompt), ("bare", "")):
                    tx = embed_texts(m, [pre + q for q in qs]); ap = []
                    for v, q in zip(tx, queries):
                        y = np.zeros(n, bool); y[q["yes"]] = True
                        k = np.sort(np.array(q["yes"] + q["no"], int)) if "no" in q else np.arange(n)
                        ap.append(precision(im8[k] @ v, y[k]))
                    ok = [x for x in ap if x is not None]
                    r["words"][how] = {"prompt": pre, "map": round(float(np.mean(ok) * 100), 2), "each": [None if x is None else round(x * 100, 1) for x in ap]}
                    r["words"][how]["cutoff"] = cutoff(im8, tx, queries)
                    w = r["words"][how]; print(key, st, how, "mAP", w["map"], {k: v for k, v in w.get("cutoff", {}).items() if k != "f1_each"}, flush=True)
            r["minutes"] = round((time.time() - t) / 60, 1); r["photos_per_second"] = round(len(files) / ti, 2)
            print(key, st, "done", r["minutes"], "min;", r["photos_per_second"], "photos/s", flush=True)
            if not LIMIT:
                os.makedirs(data.HERE + "/results", exist_ok=True)
                json.dump(r, open(f"{data.HERE}/results/{key}.{st}.json", "w"), separators=(",", ":"), ensure_ascii=False)

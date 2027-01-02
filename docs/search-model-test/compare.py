"""Puts all scores side by side: results/summary.md and results/summary.json.
Usage: compare.py [<model to compare with>]      (default: mobileclip-s0, today's model)

Ranges are 95%: the photos (or the searches) are drawn again 2,000 times with replacement. Differences are paired: both models
answer the same captions and searches, so a small difference can be certain although the two ranges overlap."""
import glob, json, os, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__)); R = HERE + "/results/"
ref = sys.argv[1] if len(sys.argv) > 1 else "mobileclip-s0"
models = json.load(open(HERE + "/models.json"))["models"]
load = lambda k, s: json.load(open(f"{R}{k}.{s}.json")) if os.path.exists(f"{R}{k}.{s}.json") else None
rng = np.random.default_rng(0)
DRAW = {}


def draws(n):
    if n not in DRAW: DRAW[n] = rng.integers(0, n, (2000, n))
    return DRAW[n]


def per_photo(ranks, k, photos):
    """share of a photo's captions that found it among the first k"""
    a = np.array([10 if c == "a" else 99 if c == "x" else int(c) for c in ranks]) <= k
    if len(a) % photos: return a.astype(float) * 100      # not the same number for each photo: caption by caption
    return a.reshape(photos, -1).mean(1) * 100


def span(x):
    b = x[draws(len(x))].mean(1); return [round(float(v), 1) for v in np.quantile(b, (.025, .975))]


def parts(key):
    """-> the lists that the ranges are made from"""
    o = {}
    c, x, w = load(key, "coco"), load(key, "xm"), load(key, "words")
    if c:
        r = c["captions"]["cap"]
        for k in (1, 5): o[f"coco_t2i_{k}"] = per_photo(r["ranks_t2i_8bit"], k, c["photos"])
        o["coco_i2t_1"] = per_photo(r["ranks_i2t_8bit"], 1, c["photos"])
        o["objects"] = np.array(c["words"]["app"]["each"], float)
    if x:
        for l in ("en", "hi"):
            for k in (1, 5): o[f"xm_{l}_t2i_{k}"] = per_photo(x["captions"][l]["ranks_t2i_8bit"], k, x["photos"])
    if w:
        o["words"] = np.array(w["words"]["app"]["each"], float); o["words_bare"] = np.array(w["words"]["bare"]["each"], float)
        o["shown"] = np.array(w["words"]["app"]["cutoff"]["f1_each"], float)
    return o


keys = [m["key"] for m in models]; keys += [k + "-w8" for k in keys if load(k + "-w8", "coco") or load(k + "-w8", "words")]
names = {m["key"]: m["name"] for m in models}; names.update({k: names[k[:-3]] + ", weights in 8 bits" for k in keys if k.endswith("-w8")})
info = {m["key"]: m for m in models}
base = parts(ref); out = {}
for k in keys:
    p = parts(k)
    if not p: continue
    e = {"name": names[k], "scores": {}}
    for n, v in p.items():
        e["scores"][n] = {"value": round(float(v.mean()), 1), "range": span(v)}
        if k != ref and n in base and len(base[n]) == len(v):
            d = v - base[n]; e["scores"][n].update(difference=round(float(d.mean()), 1), difference_range=span(d))
    for s in ("coco", "xm", "words"):
        j = load(k, s)
        if j:
            e.update(parameters=j["parameters"], dimensions=j["dimensions"], picture_size=j["picture_size"]); e.setdefault("photos_per_second", {})[s] = j["photos_per_second"]
            if s == "coco": e["protocol"] = {a: j["captions"]["cap"][a] for a in ("t2i", "i2t", "t2i_8bit", "i2t_8bit")}; e["paper"] = info.get(k, {}).get("paper")
            if s == "xm": e["languages"] = {l: v["t2i_8bit"] for l, v in j["captions"].items()}
    f = f"{R}speed.{k}.json"
    if os.path.exists(f): e["speed"] = json.load(open(f))
    out[k] = e
json.dump(out, open(R + "summary.json", "w"), indent=1, ensure_ascii=False)
cols = [("coco_t2i_1", "COCO, first"), ("coco_t2i_5", "COCO, first 5"), ("coco_i2t_1", "COCO, photo to text"), ("xm_en_t2i_1", "XM3600 English, first"), ("xm_en_t2i_5", "XM3600 English, first 5"),
        ("xm_hi_t2i_5", "XM3600 Hindi, first 5"), ("objects", "COCO objects, mAP"), ("words", "Short searches, mAP"), ("shown", "Right photos shown, F1")]
t = ["| Model | " + " | ".join(c for _, c in cols) + " |", "|" + " --- |" * (len(cols) + 1)]
order = sorted(out, key=lambda k: -np.mean([out[k]["scores"][c]["value"] for c in ("coco_t2i_5", "xm_en_t2i_5", "words") if c in out[k]["scores"]]))
for k in order:
    s = out[k]["scores"]
    t.append(f"| {out[k]['name']} | " + " | ".join(f"{s[c]['value']} ({s[c]['range'][0]}–{s[c]['range'][1]})" if c in s else "" for c, _ in cols) + " |")
d = ["", f"Difference to {names[ref]}, same captions and searches (95% range):", "", t[0], t[1]]
for k in order:
    s = out[k]["scores"]
    if k != ref: d.append(f"| {out[k]['name']} | " + " | ".join(f"{s[c]['difference']:+} ({s[c]['difference_range'][0]:+} to {s[c]['difference_range'][1]:+})" if "difference" in s.get(c, {}) else "" for c, _ in cols) + " |")
open(R + "summary.md", "w").write("\n".join(t + d) + "\n"); print("\n".join(t + d))

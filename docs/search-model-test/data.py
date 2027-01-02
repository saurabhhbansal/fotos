"""Gets the public test photos and their texts. Usage: data.py <folder> <set> [<set> …]   (sets: coco, xm, words)
coco   COCO 2014, the 5,000 test photos of Karpathy's split with 5 captions each: the split that papers report
xm     Crossmodal-3600: 3,600 photos from around the world, captions written by people in 36 languages
words  Open Images V7 validation, labels checked by people: the photos and short searches of queries.json"""
import collections, csv, io, json, os, sys, tarfile, time, urllib.request, zipfile
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__))
KARPATHY = "https://storage.googleapis.com/sfr-vision-language-research/datasets/coco_karpathy_test.json"
COCO = "https://s3.amazonaws.com/images.cocodataset.org/"
XM = ("https://open-images-dataset.s3.amazonaws.com/crossmodal-3600/images.tgz", "https://google.github.io/crossmodal-3600/web-data/captions.zip")
OPEN = "https://open-images-dataset.s3.amazonaws.com/validation/%s.jpg"
LANGS = ("en", "hi", "bn", "te", "de", "es", "fr", "ja")


def get(url, to=None):
    for t in range(6):
        try:
            with urllib.request.urlopen(url, timeout=120) as r: b = r.read()
            break
        except Exception as e:
            if t == 5: raise RuntimeError(f"{url}: {e}")
            time.sleep(2 ** t)
    if to is None: return b
    with open(to + ".part", "wb") as f: f.write(b)
    os.replace(to + ".part", to)


def many(pairs):
    pairs = [(u, p) for u, p in pairs if not os.path.exists(p)]
    for p in {os.path.dirname(p) for _, p in pairs}: os.makedirs(p, exist_ok=True)
    with ThreadPoolExecutor(24) as ex: list(ex.map(lambda a: get(*a), pairs))


def coco(d):
    """-> photo files, {"cap": (texts, photo of each text)}, short searches"""
    d += "/coco"; os.makedirs(d, exist_ok=True)
    f = d + "/test.json"
    if not os.path.exists(f):
        rows = json.loads(get(KARPATHY))
        ids = {int(r["image"].split("_")[-1][:-4]): n for n, r in enumerate(rows)}
        with zipfile.ZipFile(io.BytesIO(get(COCO + "annotations/annotations_trainval2014.zip"))) as z:
            a = json.loads(z.read("annotations/instances_val2014.json"))
        name = {c["id"]: c["name"] for c in a["categories"]}
        has = collections.defaultdict(set)
        for x in a["annotations"]:
            if x["image_id"] in ids: has[x["category_id"]].add(ids[x["image_id"]])
        json.dump({"files": [r["image"] for r in rows], "captions": [r["caption"][:5] for r in rows],
                   "objects": [{"q": name[c], "yes": sorted(has[c])} for c in sorted(name) if has[c]]}, open(f, "w"))
    j = json.load(open(f))
    files = [d + "/" + os.path.basename(x) for x in j["files"]]
    many([(COCO + "val2014/" + os.path.basename(x), x) for x in files])
    s = [(c.strip(), n) for n, cs in enumerate(j["captions"]) for c in cs]
    return files, {"cap": tuple(map(list, zip(*s)))}, j["objects"]


def xm(d):
    d += "/xm"; os.makedirs(d, exist_ok=True)
    if not os.path.exists(d + "/done"):
        with tarfile.open(fileobj=io.BytesIO(get(XM[0]))) as t:
            for m in t:
                if m.isfile() and m.name.lower().endswith((".jpg", ".jpeg", ".png")):
                    open(d + "/" + os.path.basename(m.name), "wb").write(t.extractfile(m).read())
        with zipfile.ZipFile(io.BytesIO(get(XM[1]))) as z:
            n = next(x for x in z.namelist() if x.endswith("captions.jsonl"))
            open(d + "/captions.jsonl", "wb").write(z.read(n))
        open(d + "/done", "w").close()
    rows = [json.loads(l) for l in open(d + "/captions.jsonl", encoding="utf-8")]
    have = {os.path.splitext(x)[0]: x for x in os.listdir(d)}
    rows = [r for r in rows if r["image/key"] in have]
    out = {}
    for l in LANGS:
        s = [(c.strip(), n) for n, r in enumerate(rows) for c in r[l]["caption"]]
        out[l] = tuple(map(list, zip(*s)))
    return [d + "/" + have[r["image/key"]] for r in rows], out, []


def words(d):
    d += "/words"
    j = json.load(open(HERE + "/queries.json"))
    files = [f"{d}/{i}.jpg" for i in j["images"]]
    many([(OPEN % i, f) for i, f in zip(j["images"], files)])
    return files, {}, j["queries"]


SETS = {"coco": coco, "xm": xm, "words": words}
if __name__ == "__main__":
    for s in sys.argv[2:]:
        t = time.time(); f, x, q = SETS[s](sys.argv[1])
        print(s, len(f), "photos;", ", ".join(f"{len(v[0])} texts {k}" for k, v in x.items()), ";", len(q), "short searches;", round(time.time() - t), "s", flush=True)

"""Turns models into the form the app would ship (Core ML, weights in 8 bits) and measures them on a Mac with an Apple chip:
size, time for one photo and one search, memory, and whether the converted file still gives the same vectors.
Usage: speed.py <model> [<model> …]      results/speed.<model>.json"""
import json, os, resource, shutil, subprocess, sys, tempfile, time, urllib.request
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__)); WORK = os.environ.get("WORK", tempfile.gettempdir() + "/fotos-speed")
PHOTOS = json.load(open(HERE + "/queries.json"))["images"][:60]


def photos():
    from PIL import Image
    os.makedirs(WORK + "/p", exist_ok=True); out = []
    for i in PHOTOS:
        f = f"{WORK}/p/{i}.jpg"
        if not os.path.exists(f): urllib.request.urlretrieve(f"https://open-images-dataset.s3.amazonaws.com/validation/{i}.jpg", f)
        out.append(Image.open(f).convert("RGB"))
    return out


def size(d): return sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(d) for f in fs)


def convert(key):
    """-> picture file, sentence file, prepared examples with PyTorch's vectors"""
    import coremltools as ct, torch, models
    from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights
    m = models.load(key); n = m.size
    ps = photos(); x = torch.stack([m.pre(p) for p in ps])
    class V(torch.nn.Module):
        def forward(s, x): return m.image(x)
    class T(torch.nn.Module):
        def forward(s, i): return m.encode_ids(i)
    sents = ["a photo of " + w for w in ("a dog", "a birthday cake", "the beach at sunset", "a child on a bicycle", "two friends at a restaurant")]
    ids = m.ids(sents)
    for mod in m.all: mod.eval()
    with torch.inference_mode(): iv = m.image(x).float().numpy(); tv = m.encode_ids(ids).float().numpy()
    out = []
    with torch.no_grad():
        for name, mod, ex, typ in (("picture", V(), x[:1].clone(), np.float32), ("sentence", T(), ids[:1].clone(), np.int32)):
            tr = torch.jit.trace(mod, ex, check_trace=False)
            c = ct.convert(tr, inputs=[ct.TensorType(name="x", shape=ex.shape, dtype=typ)], minimum_deployment_target=ct.target.iOS17, convert_to="mlprogram")
            c = linear_quantize_weights(c, OptimizationConfig(global_config=OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8")))
            f = f"{WORK}/{key}-{name}.mlpackage"; shutil.rmtree(f, ignore_errors=True); c.save(f); out.append(f)
    np.savez(f"{WORK}/{key}.npz", x=x.numpy(), ids=ids.numpy().astype("i4"), iv=iv, tv=tv)
    return out


def apple():
    """Today's model exactly as the app ships it"""
    from huggingface_hub import snapshot_download
    import models
    d = snapshot_download("apple/coreml-mobileclip", allow_patterns=["mobileclip_s0_image.mlpackage/**", "mobileclip_s0_text.mlpackage/**"])
    m = models.load("mobileclip-s0"); ps = photos()
    import torch
    x = torch.stack([m.pre(p) for p in ps]); s = ["a photo of a dog", "a photo of the beach at sunset"]
    import open_clip
    np.savez(f"{WORK}/mobileclip-s0.npz", x=x.numpy(), ids=open_clip.get_tokenizer("ViT-B-32")(s).numpy().astype("i4"), iv=m.image(x).numpy(), tv=m.text(s).numpy())
    return [d + "/mobileclip_s0_image.mlpackage", d + "/mobileclip_s0_text.mlpackage"]


def measure(key, kind, path, units):
    """Runs in a process of its own, so that the memory is the model's"""
    import coremltools as ct
    z = np.load(f"{WORK}/{key}.npz"); xs, want = (z["x"], z["iv"]) if kind == "picture" else (z["ids"], z["tv"])
    base = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    t = time.time(); m = ct.models.MLModel(path, compute_units=getattr(ct.ComputeUnit, units)); load = time.time() - t
    spec = m.get_spec().description.input[0]; image = spec.type.WhichOneof("Type") == "imageType"
    from PIL import Image
    def run(a):
        v = Image.fromarray((a.transpose(1, 2, 0) * 255).round().astype("u1")) if image else a[None].astype("f4" if kind == "picture" else "i4")
        return np.asarray(next(iter(m.predict({spec.name: v}).values())), "f8").ravel()
    run(xs[0]); run(xs[0]); ts, cs = [], []
    for k in range(60):
        a = xs[k % len(xs)]; t = time.time(); v = run(a); ts.append(time.time() - t); w = want[k % len(xs)].astype("f8")
        cs.append(float(v @ w / np.linalg.norm(v) / np.linalg.norm(w)))
    print(json.dumps({"ms": round(float(np.median(ts)) * 1000, 1), "ms_slow": round(float(np.quantile(ts, .9)) * 1000, 1), "load_s": round(load, 2),
                      "memory_mb": round((resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - base) / 1e6), "same_vector": round(min(cs), 4), "same_vector_mean": round(float(np.mean(cs)), 4)}))


if __name__ == "__main__":
    if sys.argv[1] == "--one": measure(*sys.argv[2:]); sys.exit()
    os.makedirs(WORK, exist_ok=True); os.makedirs(HERE + "/results", exist_ok=True)
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    bad = 0
    for key in sys.argv[1:]:
        t = time.time(); r = {"model": key, "machine": f"{chip}, {os.cpu_count()} cores, GitHub's macOS runner (no Neural Engine)"}
        try:
            fs = apple() if key == "mobileclip-s0" else convert(key)
            for kind, f in zip(("picture", "sentence"), fs):
                r[kind] = {"mb": round(size(f) / 1e6, 1)}
                for u in ("CPU_ONLY", "ALL"):
                    p = subprocess.run([sys.executable, __file__, "--one", key, kind, f, u], capture_output=True, text=True, timeout=900)
                    try: r[kind][u] = json.loads(p.stdout.strip().splitlines()[-1])
                    except Exception: r[kind][u] = {"error": (p.stderr or p.stdout)[-300:]}
        except Exception as e:
            r["error"] = f"{type(e).__name__}: {str(e)[:400]}"; bad += 1
        print(json.dumps(r), round(time.time() - t), "s", flush=True)
        json.dump(r, open(f"{HERE}/results/speed.{key}.json", "w"), indent=1)
        for x in os.listdir(WORK):
            if x.startswith(key): shutil.rmtree(f"{WORK}/{x}", ignore_errors=True) if os.path.isdir(f"{WORK}/{x}") else os.remove(f"{WORK}/{x}")
    sys.exit(bad == len(sys.argv) - 1)

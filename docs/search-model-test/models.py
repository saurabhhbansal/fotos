"""Loads a model of models.json: picture preparation, picture -> vector, sentence -> vector. No code from model pages is run."""
import json, os
import torch
HERE = os.path.dirname(os.path.abspath(__file__))
LIST = {m["key"]: m for m in json.load(open(HERE + "/models.json"))["models"]}


class Loaded:
    """pre(PIL) -> tensor; image(batch) -> vectors; text([str]) -> vectors; prompt: what goes in front of a short search"""
    def __init__(s, pre, image, text, params, size, prompt="a photo of ", notes="", all=(), ids=None, encode_ids=None):
        s.pre, s.image, s.text, s.params, s.size, s.prompt, s.notes, s.all, s.ids, s.encode_ids = pre, image, text, params, size, prompt, notes, all, ids, encode_ids


def count(*ms): return sum(p.numel() for m in ms for p in {id(p): p for p in m.parameters()}.values())


def openclip(m):
    import open_clip
    name = m["arch"]
    model, _, pre = open_clip.create_model_and_transforms(name, pretrained=m.get("tag"))
    model.eval()
    tok = open_clip.get_tokenizer(name)
    total = count(model); v = count(model.visual)
    size = model.visual.image_size
    return Loaded(pre, model.encode_image, lambda s: model.encode_text(tok(s)), (v, total - v), size[0] if isinstance(size, (tuple, list)) else size,
                  notes=" ".join(str(pre).split()), all=[model], ids=tok, encode_ids=model.encode_text)


def onnx(m):
    """MobileCLIP-S0, today's model, as ONNX (the same weights as Apple's Core ML files; speed.py compares them)"""
    import onnxruntime as ort, open_clip, torchvision.transforms as T
    from huggingface_hub import hf_hub_download as dl
    so = ort.SessionOptions(); so.intra_op_num_threads = torch.get_num_threads()
    v, t = (ort.InferenceSession(dl(m["repo"], f), so) for f in ("onnx/vision_model.onnx", "onnx/text_model.onnx"))
    pre = T.Compose([T.Resize(256, T.InterpolationMode.BILINEAR), T.CenterCrop(256), T.Lambda(lambda i: i.convert("RGB")), T.ToTensor()])
    tok = open_clip.get_tokenizer("ViT-B-32")
    vi, ti = v.get_inputs()[0].name, t.get_inputs()[0].name
    return Loaded(pre, lambda x: torch.from_numpy(v.run(None, {vi: x.numpy()})[0]), lambda s: torch.from_numpy(t.run(None, {ti: tok(s).numpy()})[0]),
                  m["params"], 256, notes=" ".join(str(pre).split()))


def hf_clip(m):
    """CLIP models in the Hugging Face layout (TinyCLIP)"""
    from transformers import CLIPModel
    import open_clip, torchvision.transforms as T
    model = CLIPModel.from_pretrained(m["repo"]).eval(); n = model.config.vision_config.image_size
    pre = T.Compose([T.Resize(n, T.InterpolationMode.BICUBIC), T.CenterCrop(n), T.Lambda(lambda i: i.convert("RGB")), T.ToTensor(),
                     T.Normalize(open_clip.constants.OPENAI_DATASET_MEAN, open_clip.constants.OPENAI_DATASET_STD)])
    tok = open_clip.get_tokenizer("ViT-B-32")
    def text(i):
        eot = i.argmax(-1); mask = (torch.arange(77)[None] <= eot[:, None]).long()
        return model.text_projection(model.text_model(input_ids=i, attention_mask=mask).last_hidden_state[torch.arange(len(i)), eot])
    return Loaded(pre, lambda x: model.visual_projection(model.vision_model(pixel_values=x).pooler_output), lambda s: text(tok(s)),
                  (count(model.vision_model, model.visual_projection), count(model.text_model, model.text_projection)), n,
                  notes=" ".join(str(pre).split()), all=[model], ids=tok, encode_ids=text)


def hf_dual(m):
    """Two-part models that the transformers library knows (TIPSv2, MetaCLIP 2, SigLIP)"""
    from transformers import AutoModel, AutoProcessor
    model = AutoModel.from_pretrained(m["repo"], dtype=torch.float32).eval(); proc = AutoProcessor.from_pretrained(m["repo"])
    proc.image_processor.size = {"height": m["size"], "width": m["size"]}
    out = lambda o: getattr(o, "pooler_output", o)
    kw = dict(padding="max_length", truncation=True, return_tensors="pt"); kw.update(m.get("text", {}))
    vis = model.vision_model if hasattr(model, "vision_model") else model.vision_encoder
    v = count(vis); total = count(model)
    return Loaded(lambda i: proc(images=i.convert("RGB"), return_tensors="pt")["pixel_values"][0], lambda x: out(model.get_image_features(pixel_values=x)),
                  lambda s: out(model.get_text_features(**proc(text=s, **kw))), (v, total - v), m["size"], all=[model],
                  ids=lambda s: proc(text=s, **kw)["input_ids"], encode_ids=lambda i: out(model.get_text_features(input_ids=i)))


def sentence(m):
    """EmbeddingGemma 2, one model for pictures and sentences"""
    from sentence_transformers import SentenceTransformer
    model = SentenceTransformer(m["repo"], device="cpu", config_kwargs={"audio_config": None}, model_kwargs={"dtype": torch.float32})
    if m.get("detail"): model[0].processor.image_processor.max_soft_tokens = m["detail"]
    parts = {n: count(c) for n, c in model[0].named_modules() if n.count(".") <= 1 and any(True for _ in c.parameters())}
    print("parts", parts, flush=True)
    def image(x): return model.encode(x, convert_to_tensor=True, normalize_embeddings=True, batch_size=m.get("batch", 4))
    def text(s): return model.encode(s, prompt_name=m["prompt_name"], convert_to_tensor=True, normalize_embeddings=True, batch_size=32)
    return Loaded(None, image, text, m["params"], m["size"], prompt=m.get("prompt", "a photo of "), notes=json.dumps(model.prompts), all=[model])


def round_weights(*modules):
    """Rounds all big weights to 8 bits, one scale per row, as coremltools does for the app's file"""
    done = set()
    for mod in modules:
        for p in mod.parameters():
            if p.dim() < 2 or p.numel() < 2048 or id(p) in done: continue
            done.add(id(p)); f = p.data.flatten(1); s = f.abs().amax(1, keepdim=True).clamp_min(1e-12) / 127
            p.data = ((f / s).round().clamp(-127, 127) * s).view_as(p)


def load(key):
    """A key that ends in -w8 is the same model with its weights in 8 bits"""
    m = LIST[key.removesuffix("-w8")]
    l = {"openclip": openclip, "onnx": onnx, "hf_clip": hf_clip, "hf_dual": hf_dual, "sentence": sentence}[m["loader"]](m)
    if key.endswith("-w8"): round_weights(*l.all)
    return l

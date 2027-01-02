"""Asks Hugging Face for every picture-and-text model it lists, newest and most used first, so that nothing new is missed.
Prints: created, downloads, likes, licence tag, size in M parameters, name."""
from huggingface_hub import HfApi
api = HfApi(); seen = {}
for tag in ("zero-shot-image-classification", "image-feature-extraction", "feature-extraction", "image-text-retrieval", "sentence-similarity"):
    for sort, n in (("created_at", 400), ("downloads", 400), ("likes", 250), ("trending_score", 100)):
        try:
            for m in api.list_models(filter=tag, sort=sort, limit=n, expand=["createdAt", "downloads", "likes", "tags", "safetensors", "gated"]): seen[m.id] = m
        except Exception as e: print("ERR", tag, sort, str(e)[:150])
for term in ("siglip", "clip", "tipsv2", "pe-core", "embeddinggemma", "mobileclip", "metaclip", "openvision", "tulip", "clipstral", "multimodal embedding", "image-text embedding"):
    for sort in ("created_at", "downloads"):
        try:
            for m in api.list_models(search=term, sort=sort, limit=60, expand=["createdAt", "downloads", "likes", "tags", "safetensors", "gated"]): seen[m.id] = m
        except Exception as e: print("ERR", term, str(e)[:150])
words = ("clip", "siglip", "tips", "pe-core", "image-text", "multimodal", "vision", "zero-shot-image", "embeddinggemma")
for m in sorted(seen.values(), key=lambda m: str(m.created_at), reverse=True):
    tags = m.tags or []; text = (m.id + " " + " ".join(tags)).lower()
    if not any(w in text for w in words): continue
    if (m.downloads or 0) < 300 and (m.likes or 0) < 5: continue
    lic = next((t[8:] for t in tags if t.startswith("license:")), "-")
    size = round(m.safetensors.total / 1e6) if getattr(m, "safetensors", None) else "?"
    print(str(m.created_at)[:10], m.downloads, m.likes, lic, size, "gated" if m.gated else "", m.id, sep=" | ")

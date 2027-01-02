"""Lists the models and sets that have no scores yet."""
import json, os
h = os.path.dirname(os.path.abspath(__file__))
for m in json.load(open(h + "/models.json"))["models"]:
    s = [x for x in ("coco", "words", "xm") if not os.path.exists(f"{h}/results/{m['key']}.{x}.json")]
    if s: print(json.dumps({"model": m["key"], "sets": " ".join(s)}))

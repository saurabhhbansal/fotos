#!/usr/bin/env python3
"""crash-thread.py <report…> – what a crashed program was doing: the reason and the frames of the thread it happened on."""
import json, sys

for path in sys.argv[1:]:
    try:
        d = json.loads(open(path, errors="replace").read().split("\n", 1)[1])
        images = d["usedImages"]
        print("==", d.get("procName"), json.dumps(d.get("exception")), json.dumps(d.get("termination")), json.dumps(d.get("asi")))
        thread = next(t for t in d["threads"] if t.get("triggered"))
        for f in thread["frames"][:40]:
            place = f"{f['sourceFile']}:{f.get('sourceLine')}" if "sourceFile" in f else ""
            print("  ", images[f["imageIndex"]].get("name", "?"), f.get("symbol", hex(f["imageOffset"])), place)
    except Exception as e:
        print(f"{path}: not readable ({e})")

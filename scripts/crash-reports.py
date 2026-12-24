#!/usr/bin/env python3
"""crash-reports.py <test log> <report…> – exit 1 if the app crashed.

iOS also writes a report (ExcUserFault_…) when one of its own services misbehaves inside the app, which goes on. Such a
report does not count when both are certain: nothing of the app is on the thread it is about, and the same process was
still there later, until the test ended it by itself. Everything else is a crash.
"""
import json, os, re, sys

log = open(sys.argv[1], errors="replace").read()
crashed = False
for path in sys.argv[2:]:
    name = os.path.basename(path)
    try:
        d = json.loads(open(path, errors="replace").read().split("\n", 1)[1])
        images = d["usedImages"]
        thread = next(t for t in d["threads"] if t.get("triggered"))
        ours = [f for f in thread["frames"] if images[f["imageIndex"]].get("name", "").startswith("HomeRoll")]
        # "Terminate org.homeroll.drime:<pid>": XCTest found it running when it started the app again
        went_on = re.search(r"Terminate org\.homeroll\.drime:%d\b" % d["pid"], log) is not None
        harmless = name.startswith("ExcUserFault") and not ours and went_on
    except Exception as e:
        print(f"{name}: not readable ({e})")
        harmless = False
    print(f"{name}: " + ("a complaint of iOS about itself, the app went on" if harmless else "the app crashed"))
    crashed = crashed or not harmless
sys.exit(1 if crashed else 0)

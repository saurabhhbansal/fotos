"""Stress test (macOS): samples the app in the simulator while its main thread is blocked.
Usage: watch-hangs.py <report of the app> <folder>"""
import json, os, subprocess, sys, time

report, folder = sys.argv[1:3]
n = 0
while n < 25:
    time.sleep(0.3)
    try:
        with open(report) as f: r = json.load(f)
    except (OSError, ValueError): continue
    if r.get("blocked", 0) < 1000 or time.time() - r.get("at", 0) > 2: continue
    n += 1
    out = os.path.join(folder, f"hang-{n:02}-{time.strftime('%H%M%S', time.gmtime())}.txt")
    subprocess.run(["sample", str(r["pid"]), "1", "-mayDie", "-file", out], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    time.sleep(1)

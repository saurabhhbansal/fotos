"""Stress test (macOS): notes what else the Mac is doing while the main thread of the app in the simulator is blocked. (Where the app
stands, it says itself: StressReport. Samples from outside took a minute each on the busy Mac and made it busier.)
Usage: watch-hangs.py <report of the app> <folder>"""
import json, os, subprocess, sys, time

report, folder = sys.argv[1:3]
log = open(os.path.join(folder, "watcher.txt"), "w", buffering=1)
def note(*a): print(time.strftime("%H:%M:%S", time.gmtime()), *a, file=log)
def run(*a):
    try:
        r = subprocess.run(a, capture_output=True, text=True, timeout=60)
        return r.returncode, (r.stdout + r.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as e: return -1, str(e)

n = 0
quiet = False
note("watching", report)
while n < 40:
    time.sleep(0.25)
    try:
        with open(report) as f: r = json.load(f)
    except (OSError, ValueError): continue
    silent = time.time() - r.get("at", 0)
    if silent > 2:
        # the app has ended, is suspended, or the whole Mac stands still
        if not quiet: note(f"no report for {silent:.1f} s, load {os.getloadavg()}")
        quiet = True
        continue
    quiet = False
    if r.get("blocked", 0) < 800: continue
    n += 1
    note(f"blocked for {r['blocked']} ms, load {os.getloadavg()}")
    note(run("ps", "-Aro", "%cpu,comm")[1].split("\n")[1:7])
    time.sleep(0.75)
note("done")

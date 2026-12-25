#!/usr/bin/env python3
"""crash-reports.py <test log> <widget log> <report…> – exit 1 if the app or its widget crashed.

iOS also writes a report (ExcUserFault_…) when one of its own services misbehaves inside the app, which goes on. Such a
report does not count when both are certain: nothing of the app is on the thread it is about, and the same process was
still there later: the app until the test ended it by itself, the widget (which no test ends) because it wrote to the system's
log at least a second after the report, or began and finished a whole piece of work after it. Everything else is a crash.
"""
import datetime, json, os, re, sys

log = open(sys.argv[1], errors="replace").read()
widget = open(sys.argv[2], errors="replace").read()
crashed = False


def wrote_later(d):
    """The same widget process wrote a line a second or more after the report, or began and finished a whole piece of work
    after it (iOS asks for a batch of pictures; "Batch end … success" with the number of a batch begun after the report)."""
    zone = r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})"
    report = datetime.datetime.strptime(d["captureTime"], "%Y-%m-%d %H:%M:%S.%f %z").astimezone().replace(tzinfo=None)
    lines = [(datetime.datetime.strptime(t, "%Y-%m-%d %H:%M:%S.%f"), text)
             for t, text in re.findall(rf"^{zone}\d* .*?\bFotosWidget\[{d['pid']}:(.*)$", widget, re.M)]
    if any(t >= report + datetime.timedelta(seconds=1) for t, _ in lines):
        return True
    begun = set()
    for t, text in lines:
        if t <= report: continue
        if m := re.search(r"Batch begin \(([\w-]+)\)", text): begun.add(m[1])
        elif (m := re.search(r"Batch end \(([\w-]+)\) - success", text)) and m[1] in begun: return True
    return False


for path in sys.argv[3:]:
    name = os.path.basename(path)
    try:
        d = json.loads(open(path, errors="replace").read().split("\n", 1)[1])
        images = d["usedImages"]
        thread = next(t for t in d["threads"] if t.get("triggered"))
        ours = [f for f in thread["frames"] if images[f["imageIndex"]].get("name", "").startswith("Fotos")]
        # "Terminate org.homeroll.drime:<pid>": XCTest found it running when it started the app again
        went_on = re.search(r"Terminate org\.homeroll\.drime:%d\b" % d["pid"], log) is not None
        if d.get("procName") == "FotosWidget":
            went_on = wrote_later(d)
        harmless = name.startswith("ExcUserFault") and not ours and went_on
    except Exception as e:
        print(f"{name}: not readable ({e})")
        harmless = False
    print(f"{name}: " + ("a complaint of iOS about itself, it went on" if harmless else "a crash"))
    crashed = crashed or not harmless
sys.exit(1 if crashed else 0)

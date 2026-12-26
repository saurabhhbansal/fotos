#!/usr/bin/env python3
"""The Mac's part of the films: does what the test asks for in /tmp/hr-site/mac.want."""
import os, signal, subprocess, sys, time
bus, out, phone = "/tmp/hr-site", "/tmp/hr-shots", sys.argv[1]
def sim(*a): return subprocess.run(["xcrun", "simctl", *a], capture_output=True, text=True)
film = None
while True:
    if not os.path.exists(bus + "/mac.want"): time.sleep(0.05); continue
    want = open(bus + "/mac.want").read().split(); os.remove(bus + "/mac.want"); t = time.time()
    if want[0] == "look": sim("ui", phone, "appearance", want[1])
    elif want[0] == "enroll":
        sim("spawn", phone, "notifyutil", "-s", "com.apple.BiometricKit.enrollmentChanged", "1"); sim("spawn", phone, "notifyutil", "-p", "com.apple.BiometricKit.enrollmentChanged")
    elif want[0] == "face": sim("spawn", phone, "notifyutil", "-p", "com.apple.BiometricKit_Sim.pearl.match")
    elif want[0] == "film":
        log = open(f"{out}/{want[1]}.rec.txt", "w+")
        film = subprocess.Popen(["xcrun", "simctl", "io", phone, "recordVideo", "--codec", "h264", "--mask", "ignored", "--force", f"{out}/{want[1]}.mov"], stdout=log, stderr=log)
        for _ in range(150):
            if "started" in open(log.name).read(): break
            time.sleep(0.05)
    elif want[0] == "cut" and film:
        film.send_signal(signal.SIGINT)
        try: film.wait(40)
        except subprocess.TimeoutExpired: film.kill()
        film = None
    print(f"{time.time():.2f} {' '.join(want)} {time.time() - t:.2f}s", flush=True)
    open(bus + "/mac.done", "w").close()

"""Watchdog: detect silent build deaths via log-growth cessation, relaunch.
Death signature: build_driver.log byte count unchanged across two polls 3min apart
while no binary exists. Verilation/compile write output continuously when alive."""
import sys, os, time, subprocess

def sh(cmd):
    p = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd, '--allow-overlap'],
                       capture_output=True, text=True, timeout=90)
    return p.stdout or ''

def state(tag):
    txt = sh(f"ls /opt/testharness/runs/{tag}/output/model/Variane_testharness 2>/dev/null && echo RDY; "
             f"stat -c %s /opt/testharness/runs/{tag}/output/model/build.log 2>/dev/null || stat -c %s /opt/testharness/runs/{tag}/output/build_driver.log 2>/dev/null || echo 0")
    lines = txt.splitlines()
    rdy = any('RDY' in l for l in lines)
    nums = [int(l.strip()) for l in lines if l.strip().isdigit()]
    return rdy, (nums[0] if nums else 0)

print("build watchdog armed", flush=True)
tags = ['hyp8-witness-fesup', ]
relaunched = {t: 0 for t in tags}
lastsize = {t: -1 for t in tags}
stallcount = {t: 0 for t in tags}
done = set()
for i in range(70):  # ~3.5h at 3min/poll
    for tag in tags:
        if tag in done:
            continue
        try:
            rdy, size = state(tag)
        except Exception:
            continue
        if rdy:
            print(f"{tag}: BINARY READY", flush=True)
            done.add(tag)
            continue
        if size > 0 and size == lastsize[tag]:
            stallcount[tag] += 1
        else:
            stallcount[tag] = 0
        lastsize[tag] = size
        if stallcount[tag] >= 3:
            if relaunched[tag] >= 3:
                print(f"{tag}: DEAD after 3 relaunches — giving up", flush=True)
                done.add(tag)
                continue
            print(f"{tag}: log stalled {size}B x{stallcount[tag]} — relaunching #{relaunched[tag]+1}", flush=True)
            sh(f"cd /opt/testharness/runs/{tag} && pgrep -f '{tag}' | xargs -r kill 2>/dev/null; (setsid nohup bash launch.sh >/dev/null 2>&1 </dev/null &) && echo relaunched")
            relaunched[tag] += 1
            stallcount[tag] = 0
            lastsize[tag] = -1
    if len(done) == 2:
        print("both builds done", flush=True)
        break
    time.sleep(180)
print("WATCHDOG DONE", flush=True)

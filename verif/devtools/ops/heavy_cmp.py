#!/usr/bin/env python3
# Matched-subset cycles/sec comparison on the heaviest ue_* sessions.
# Reads prev/improved per-session cpu from arm files; runs nofork binary.
import subprocess, re, sys, time

ROOT = "/mnt/e/cva6/verif/tb/apu"
SIMS = {
    "prev":     "/home/etcim/apu-out/vgtop-prev/sim/tb_g6lc_apu_vgtop",
    "improved": "/home/etcim/apu-out/vgtop-impr/sim/tb_g6lc_apu_vgtop",
    "nofork":   "/home/etcim/apu-out/vgtop-nofork/sim/tb_g6lc_apu_vgtop",
}

def load(arm):
    d = {}
    for ln in open(f"/tmp/arm_{arm}.txt"):
        p = ln.split()
        if len(p) >= 4 and p[1].isdigit():
            d[p[0]] = (int(p[1]), float(p[2]))
    return d

prev, impr = load("prev"), load("improved")
heavy = sorted(prev, key=lambda s: -prev[s][0])[:18]

def run(sim, sess):
    xok = ["+xf_ok"] if sess.startswith("ue_cpos_") else []
    t0 = time.time()
    out = subprocess.run(["/usr/bin/time", "-f", "%U %S", sim,
                          f"+vec={sess}"] + xok,
                         capture_output=True, text=True, cwd=ROOT).stderr
    m = re.search(r"cycles=(\d+)", out)
    t = re.findall(r"([\d.]+) ([\d.]+)\s*$", out, re.M)
    cpu = sum(float(a) + float(b) for a, b in t[-1:]) if t else 0.0
    return int(m.group(1)) if m else 0, cpu

tot = {k: [0, 0.0] for k in SIMS}
print(f"{'session':28s} {'prev':>9s} {'impr':>9s} {'nofork':>9s}  (cyc/s)")
for s in heavy:
    row = f"{s:28s}"
    for arm in ("prev", "improved", "nofork"):
        if arm == "nofork":
            c, cpu = run(SIMS[arm], s)
        else:
            c, cpu = prev[s] if arm == "prev" else impr[s]
        cs = c / cpu if cpu else 0
        tot[arm][0] += c; tot[arm][1] += cpu
        row += f" {cs:9,.0f}"
    print(row, flush=True)

print("-" * 70)
for arm in ("prev", "improved", "nofork"):
    c, cpu = tot[arm]
    print(f"{arm:9s} heavy18 total: {c:,} cyc {cpu:7.1f}s cpu -> {c/cpu:,.0f} cyc/s")

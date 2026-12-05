"""Poll for mc-directed-supprobe completion and auto-extract the supply verdict."""
import subprocess, os, time, sys
env = dict(os.environ); env["PYTHONUTF8"]="1"
def probe(cmd):
    for _ in range(2):
        try:
            r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=90)
            return r.stdout or ""
        except Exception:
            time.sleep(5)
    return ""

DEADLINE = time.time() + 4.5*3600
print("AUTO_VERDICT armed", flush=True)
while time.time() < DEADLINE:
    out = probe("grep -l 'disp-supply.*FINAL' /opt/testharness/runs/mc-directed-supprobe/output/mc_aluflat.log /opt/testharness/runs/mc-directed-supprobe/output/mc_aluunroll.log 2>/dev/null | wc -l")
    n = 0
    for l in out.splitlines():
        l = l.strip()
        if l.isdigit(): n = int(l)
    print(f"AUTO_VERDICT files_ready={n}", flush=True)
    if n >= 2:
        cp = subprocess.run(["python",".devin-tmp/extract_supply_verdict.py"], capture_output=True, text=True, env=env, timeout=300)
        print(cp.stdout[-1500:], flush=True)
        print("AUTO_VERDICT_DONE", flush=True)
        sys.exit(0)
    time.sleep(300)
print("AUTO_VERDICT_TIMEOUT", flush=True)

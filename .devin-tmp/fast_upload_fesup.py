import sys, os
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th
from pathlib import Path
import hashlib, time

WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
r = th.Remote(th.HOST)
r.start_master()
try:
    local = Path(f"{WS}/core/fetch_B/frontend.sv")
    remote = f"/opt/testharness/src/closure-mc-supprobe/{WS}/core/fetch_B/frontend.sv"
    r.push(local, remote)
    want = hashlib.md5(local.read_bytes()).hexdigest()
    p = r.run(f"md5sum {remote} | cut -c1-32", check=False, capture=True, timeout=30)
    lines = [l.strip() for l in (p.stdout or '').splitlines() if len(l.strip())==32 and all(c in '0123456789abcdef' for c in l.strip())]
    got = lines[-1] if lines else "none"
    print("upload:", "MATCH" if got==want else f"MISMATCH got={got} want={want}", flush=True)
    if got != want:
        sys.exit(1)
    # stage the fesup run dir from the supprobe launch template
    stg = r.run(
        "mkdir -p /opt/testharness/runs/hyp8-witness-fesup && "
        "sed 's/hyp8-witness-supprobe/hyp8-witness-fesup/g' /opt/testharness/runs/hyp8-witness-supprobe/launch.sh "
        "> /opt/testharness/runs/hyp8-witness-fesup/launch.sh && chmod +x /opt/testharness/runs/hyp8-witness-fesup/launch.sh && echo STAGED",
        check=False, capture=True, timeout=30)
    print("stage:", (stg.stdout or '').strip()[:80], flush=True)
    p2 = r.run("cd /opt/testharness/runs/hyp8-witness-fesup && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED", check=False, capture=True, timeout=30)
    print("launch:", (p2.stdout or '').strip()[:60], flush=True)
    time.sleep(8)
    p3 = r.run("pgrep -af 'witness-fesup' | grep -v pgrep | head -2; tail -1 /opt/testharness/runs/hyp8-witness-fesup/output/build_driver.log 2>/dev/null | cut -c1-80", check=False, capture=True, timeout=30)
    print("state:", (p3.stdout or '').strip()[:200], flush=True)
finally:
    r.close()
print("FESUP_STAGE_DONE", flush=True)

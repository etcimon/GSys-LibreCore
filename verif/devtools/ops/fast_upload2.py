import sys, os
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th
from pathlib import Path

WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
r = th.Remote(th.HOST)
r.start_master()
try:
    local = Path(f"{WS}/core/ooo/g6lc_ooo_dispatch.sv")
    remote = f"/opt/testharness/src/closure-mc-supprobe/{WS}/core/ooo/g6lc_ooo_dispatch.sv"
    r.push(local, remote)
    import hashlib
    want = hashlib.md5(local.read_bytes()).hexdigest()
    p = r.run(f"md5sum {remote} | cut -c1-32", check=False, capture=True, timeout=30)
    lines = [l.strip() for l in (p.stdout or '').splitlines() if len(l.strip())==32 and all(c in '0123456789abcdef' for c in l.strip())]
    got = lines[-1] if lines else "none"
    print("upload:", "MATCH" if got==want else f"MISMATCH got={got} want={want}", flush=True)
    if got == want:
        r.run("pkill -f 'runs/hyp8-witness-supprobe/launch' 2>/dev/null; true", check=False, capture=True, timeout=20)
        import time; time.sleep(2)
        p2 = r.run("cd /opt/testharness/runs/hyp8-witness-supprobe && rm -rf output/model output/build_driver.log && nohup bash launch.sh >/dev/null 2>&1 & echo RELAUNCHED", check=False, capture=True, timeout=30)
        print("relaunch rc:", p2.returncode, flush=True)
        import time; time.sleep(8)
        p3 = r.run("pgrep -af 'witness-supprobe' | grep -v pgrep | head -2; tail -1 /opt/testharness/runs/hyp8-witness-supprobe/output/build_driver.log 2>/dev/null | cut -c1-80", check=False, capture=True, timeout=30)
        print("state:", (p3.stdout or '').strip()[:200], flush=True)
finally:
    r.close()
print("FAST_UPLOAD_DONE", flush=True)

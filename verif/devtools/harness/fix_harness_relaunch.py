import sys, os
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th
from pathlib import Path
import hashlib

r = th.Remote(th.HOST)
r.start_master()
try:
    local = Path("verif/regress/remote/hyp8/hyp8-build-harness.sh")
    remote = "/opt/testharness/src/closure-mc-supprobe/verif/regress/remote/hyp8/hyp8-build-harness.sh"
    r.push(local, remote)
    want = hashlib.md5(local.read_bytes()).hexdigest()
    p = r.run(f"md5sum {remote} | cut -c1-32", check=False, capture=True, timeout=30)
    lines = [l.strip() for l in (p.stdout or '').splitlines() if len(l.strip())==32]
    got = lines[-1] if lines else "none"
    print("harness upload:", "MATCH" if got==want else f"MISMATCH {got}", flush=True)
    if got == want:
        p2 = r.run("bash -n /opt/testharness/src/closure-mc-supprobe/verif/regress/remote/hyp8/hyp8-build-harness.sh && echo SYNTAX_OK", check=False, capture=True, timeout=20)
        print("syntax:", "OK" if "SYNTAX_OK" in (p2.stdout or "") else "STILL BROKEN", flush=True)
        if "SYNTAX_OK" in (p2.stdout or ""):
            p3 = r.run("cd /opt/testharness/runs/hyp8-witness-supprobe && nohup bash launch.sh >/dev/null 2>&1 & echo RELAUNCHED", check=False, capture=True, timeout=30)
            print("relaunch rc:", p3.returncode, flush=True)
finally:
    r.close()
print("DONE", flush=True)

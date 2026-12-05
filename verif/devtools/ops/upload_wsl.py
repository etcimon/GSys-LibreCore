"""WSL-side uploader: uses r.push (native rsync) — run inside WSL.
usage: python3 upload_wsl.py <local-wsl-path> <remote>"""
import sys, os
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th
from pathlib import Path
import hashlib

local, remote = Path(sys.argv[1]), sys.argv[2]
r = th.Remote(th.HOST)
r.start_master()
try:
    r.push(local, remote)
    want = hashlib.md5(local.read_bytes()).hexdigest()
    ok = False
    import time
    for attempt in range(4):
        p = r.run(f"md5sum {remote} | cut -c1-32", check=False, capture=True, timeout=30)
        lines = [l.strip() for l in (p.stdout or '').splitlines()
                 if len(l.strip()) == 32 and all(c in '0123456789abcdef' for c in l.strip())]
        if lines and lines[-1] == want:
            ok = True
            break
        time.sleep(1)
    print("WSL-UPLOAD", "MATCH" if ok else f"MISMATCH got={lines[-1] if lines else 'none'} want={want}", flush=True)
    sys.exit(0 if ok else 1)
finally:
    r.close()

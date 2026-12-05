#!/usr/bin/env python3
"""Push a local file to the remote testharness host via chunked base64
through testharness_proxy.py `shell --allow-overlap`. Verifies remote md5.
Usage: push_file.py <local> <remote_dest>
"""
import base64, hashlib, subprocess, sys, os

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROXY = os.path.join(REPO, "verif", "regress", "remote", "testharness_proxy.py")
CHUNK = 5500  # base64 chars per remote append (keeps each ssh cmd modest)

def sh(cmd, timeout=60, tries=4):
    import time
    for a in range(tries):
        p = subprocess.run(
            [sys.executable, PROXY, "--timeout", str(timeout), "shell",
             "--allow-overlap", cmd],
            capture_output=True, text=True, cwd=REPO)
        out = (p.stdout or "") + (p.stderr or "")
        if p.returncode == 0:
            return 0, out
        if a + 1 < tries:
            time.sleep(1.0)
    return p.returncode, out

def main():
    local, remote = sys.argv[1], sys.argv[2]
    data = open(local, "rb").read()
    b64 = base64.b64encode(data).decode()
    lmd5 = hashlib.md5(data).hexdigest()
    tmp = "/tmp/_push_%d.b64" % os.getpid()
    print(f"[*] {local} -> {remote}  bytes={len(data)} b64={len(b64)} local_md5={lmd5}", flush=True)
    rc, out = sh(f"rm -f {tmp}")
    if rc != 0:
        print("[!] init rm failed", out[-300:]); sys.exit(1)
    nch = (len(b64) + CHUNK - 1) // CHUNK
    for i in range(nch):
        part = b64[i*CHUNK:(i+1)*CHUNK]
        # single-quote safe: base64 alphabet has no single quotes
        rc, out = sh(f"printf '%s' '{part}' >> {tmp}")
        if rc != 0:
            print(f"[!] chunk {i+1}/{nch} failed rc={rc}: {out[-300:]}"); sys.exit(1)
        print(f"    chunk {i+1}/{nch} ok", flush=True)
    rc, out = sh(f"base64 -d {tmp} > {remote} && md5sum {remote} && rm -f {tmp}")
    print(out.strip()[-400:])
    if lmd5 in out:
        print(f"[+] VERIFIED remote md5 == local ({lmd5})")
    else:
        print(f"[!] MD5 MISMATCH local={lmd5} — see remote output above")
        sys.exit(2)

if __name__ == "__main__":
    main()

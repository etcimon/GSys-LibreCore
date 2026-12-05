#!/usr/bin/env python3
"""Pull a remote file to local via chunked base64 through testharness_proxy.
Usage: pull_file.py <remote> <local>
"""
import base64, hashlib, subprocess, sys, os, time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROXY = os.path.join(REPO, "verif", "regress", "remote", "testharness_proxy.py")
CHUNK = 4000  # b64 chars per pull

def sh(cmd, timeout=60, tries=4):
    for a in range(tries):
        p = subprocess.run([sys.executable, PROXY, "--timeout", str(timeout),
                            "shell", "--allow-overlap", cmd],
                           capture_output=True, text=True, cwd=REPO)
        out = (p.stdout or "")
        # strip proxy log lines (start with [..th-proxy])
        lines = [l for l in out.splitlines() if not l.startswith("[")]
        clean = "\n".join(lines).strip()
        if p.returncode == 0 and clean:
            return clean
        time.sleep(1.5)
    return ""

def main():
    remote, local = sys.argv[1], sys.argv[2]
    sz = sh(f"wc -c < {remote}")
    import re
    m = re.search(r"(\d+)", sz)
    if not m:
        print("[!] cannot stat remote", repr(sz)); sys.exit(1)
    n = int(m.group(1))
    print(f"[*] remote {remote} bytes={n}", flush=True)
    b64 = ""
    off = 0
    while off < n:
        # dd skip bytes then base64 that slice
        cnt = min(CHUNK*3, n-off)  # b64 of cnt bytes ~ cnt*4/3; keep cmd output modest
        cmd = f"dd if={remote} bs=1 skip={off} count={cnt} 2>/dev/null | base64 -w0"
        part = sh(cmd, timeout=60)
        # keep only base64 alphabet chars
        part = "".join(c for c in part if c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        if len(part) < cnt*3//4 - 8:
            print(f"[!] short/empty chunk @off={off} got={len(part)}"); sys.exit(2)
        b64 += part
        off += cnt
        print(f"    pulled {off}/{n}", flush=True)
    data = base64.b64decode(b64)
    open(local, "wb").write(data)
    print(f"[+] wrote {local} bytes={len(data)} md5={hashlib.md5(data).hexdigest()}")

if __name__ == "__main__":
    main()

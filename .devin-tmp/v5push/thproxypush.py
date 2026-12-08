import base64, subprocess, sys, hashlib, time

def rsh(cmd, timeout=120):
    out = ""
    for i in range(3):
        try:
            r = subprocess.run(['python','verif/regress/remote/testharness_proxy.py','--timeout','100','shell','--allow-overlap',cmd], capture_output=True, timeout=timeout)
            out = (r.stdout+r.stderr).decode(errors='replace')
        except Exception as e:
            out = str(e)
        if 'completed rc=' in out:
            return out
        time.sleep(3)
    return out

def push(local, remote):
    data = open(local, 'rb').read()
    enc = base64.b64encode(data).decode()
    sha = hashlib.sha256(data).hexdigest()
    # write base64 into a temp file on remote in chunks, decode, verify sha256
    chunk = 1800
    n = 0
    tmpf = remote + ".b64tmp"
    rsh(f"rm -f {tmpf}")
    while n < len(enc):
        part = enc[n:n+chunk]
        out = rsh(f"printf '%s' '{part}' >> {tmpf}")
        if 'completed rc=0' not in out:
            print(f"FAIL chunk write at {n}")
            return False
        n += chunk
    out = rsh(f"base64 -d {tmpf} > {remote} && rm -f {tmpf} && sha256sum {remote}")
    lines = [l for l in out.splitlines() if 'th-proxy' not in l]
    got = ""
    for l in lines:
        ls = l.strip().split()
        if ls and len(ls[0]) == 64 and all(c in '0123456789abcdef' for c in ls[0]):
            got = ls[0]
            break
    if got == sha:
        print(f"pushed {local} -> {remote} sha ok ({len(data)} bytes)")
        return True
    print(f"FAIL sha mismatch: want {sha[:16]} got {got[:16] if got else 'none'}")
    print(chr(10).join(lines)[-400:])
    return False

if __name__ == "__main__":
    ok = True
    for i in range(1, len(sys.argv), 2):
        ok = push(sys.argv[i], sys.argv[i+1]) and ok
    sys.exit(0 if ok else 1)

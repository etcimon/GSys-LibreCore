"""Robust chunked file upload through the testharness proxy shell channel.
Usage: python .devin-tmp/upload_file_robust.py <local> <remote>
Per-chunk md5 verification with retries; final assembly verification."""
import sys, os, base64, hashlib, time
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th

def md5hex(b): return hashlib.md5(b).hexdigest()

def main(local, remote):
    data = open(local, 'rb').read()
    b64 = base64.b64encode(data).decode()
    want_total = md5hex(data)
    CH = 6000
    chunks = [b64[i:i+CH] for i in range(0, len(b64), CH)]
    print(f"uploading {local} ({len(data)}B) in {len(chunks)} chunks", flush=True)
    r = th.Remote(th.HOST)
    r.start_master()
    try:
        r.run("rm -rf /tmp/feup && mkdir -p /tmp/feup", check=False, capture=True, timeout=30)
        for i, ch in enumerate(chunks):
            want = md5hex(ch.encode())
            ok = False
            for attempt in range(6):
                p = r.run(f"printf '%s' '{ch}' > /tmp/feup/c{i:04d} && md5sum /tmp/feup/c{i:04d} | cut -c1-32",
                          check=False, capture=True, timeout=60)
                lines = [l.strip() for l in (p.stdout or '').splitlines()
                         if len(l.strip()) == 32 and all(c in '0123456789abcdef' for c in l.strip())]
                if lines and lines[-1] == want:
                    ok = True
                    break
                time.sleep(1 + attempt)
            if not ok:
                print(f"chunk {i} FAILED after retries", flush=True)
                sys.exit(1)
            print(f"chunk {i+1}/{len(chunks)} ok", flush=True)
        p = r.run(f"cat /tmp/feup/c* | base64 -d > /tmp/feup/out.bin && md5sum /tmp/feup/out.bin | cut -c1-32",
                  check=False, capture=True, timeout=60)
        lines = [l.strip() for l in (p.stdout or '').splitlines()
                 if len(l.strip()) == 32 and all(c in '0123456789abcdef' for c in l.strip())]
        if not lines or lines[-1] != want_total:
            print(f"assembly MISMATCH got={lines[-1] if lines else 'none'} want={want_total}", flush=True)
            sys.exit(1)
        r.run(f"mkdir -p $(dirname {remote}) && cp /tmp/feup/out.bin {remote} && rm -rf /tmp/feup && echo INSTALLED",
              check=False, capture=True, timeout=30)
        print("UPLOAD MATCH + INSTALLED", flush=True)
    finally:
        r.close()

if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])

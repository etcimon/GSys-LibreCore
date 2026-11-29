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
        r.run("rm -rf $HOME/.feup && mkdir -p $HOME/.feup", check=False, capture=True, timeout=30)
        for i, ch in enumerate(chunks):
            want = md5hex(ch.encode())
            ok = False
            for attempt in range(6):
                p = r.run(f"printf '%s' '{ch}' > $HOME/.feup/c{i:04d} && md5sum $HOME/.feup/c{i:04d} | cut -c1-32",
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
        ok = False
        for attempt in range(5):
            pc = r.run(f"cat $HOME/.feup/c* | base64 -d | cat > {remote} && md5sum {remote} | cut -c1-32",
                       check=False, capture=True, timeout=90)
            lines = [l.strip() for l in (pc.stdout or '').splitlines()
                     if len(l.strip()) == 32 and all(c in '0123456789abcdef' for c in l.strip())]
            if lines and lines[-1] == want_total:
                ok = True
                break
            print(f"install attempt {attempt} failed: {(pc.stdout or '').strip()[:100]}", flush=True)
            time.sleep(1 + attempt)
        r.run("rm -rf $HOME/.feup", check=False, capture=True, timeout=20)
        if not ok:
            print("INSTALL FAILED after retries", flush=True)
            sys.exit(1)
        print("UPLOAD MATCH + INSTALLED-VERIFIED", flush=True)
    finally:
        r.close()

if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])

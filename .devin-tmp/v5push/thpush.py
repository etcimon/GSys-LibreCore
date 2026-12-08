import base64, subprocess, sys, shlex, time

HOST = "ovh_calltorch"

def push(local, remote, tries=3):
    data = open(local, 'rb').read()
    enc = base64.b64encode(data)
    for t in range(tries):
        proc = subprocess.run(["ssh", "-T", HOST, f"base64 -d > {shlex.quote(remote)}"],
                              input=enc, capture_output=True, timeout=180)
        if proc.returncode == 0:
            print(f"pushed {local} -> {remote} ({len(data)} bytes)")
            return True
        time.sleep(2)
    print(f"FAIL push {local}: {proc.stderr[-200:]}")
    return False

if __name__ == "__main__":
    ok = True
    pairs = []
    for i in range(1, len(sys.argv), 2):
        pairs.append((sys.argv[i], sys.argv[i+1]))
    for l, r in pairs:
        ok = push(l, r) and ok
    sys.exit(0 if ok else 1)

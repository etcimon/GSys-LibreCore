import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=300):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

CL = "/opt/testharness/src/closure-mc-arb1"
local = "verif/regress/remote/hyp8/hyp8-build-harness.sh"
remote = f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh"
data = open(local,'rb').read()
want = hashlib.md5(data).hexdigest()
b64 = base64.b64encode(data).decode()
sh("rm -f /tmp/upx.b64; touch /tmp/upx.b64")
CH = 1500
def rlen():
    out = sh("wc -c < /tmp/upx.b64").strip()
    try: return int(out.split()[-1])
    except Exception: return -1
pos = 0
chunks = [(k, b64[k:k+CH]) for k in range(0, len(b64), CH)]
for idx, (k, chunk) in enumerate(chunks):
    for attempt in range(4):
        before = rlen()
        sh(f"echo -n '{chunk}' >> /tmp/upx.b64")
        after = rlen()
        if after == before + len(chunk):
            break
        # rewind: truncate file back to 'before' bytes and retry
        sh(f"truncate -s {before} /tmp/upx.b64")
    else:
        print(f"chunk {idx} unrecoverable", flush=True); raise SystemExit(1)
print("b64 final len:", rlen(), "expect:", len(b64), flush=True)
out = sh(f"base64 -d /tmp/upx.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
got = out.strip().split()[-1] if out.strip() else "none"
print("harness:", "MATCH" if got==want else f"MISMATCH got={got[:12]} want={want[:12]}", flush=True)
if got == want:
    RUN = "/opt/testharness/runs/hyp8-witness-arb1"
    print(sh(f"mkdir -p {RUN}/output/model && echo RUNDIR-OK")[:60], flush=True)
    tmpl = sh("cat /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh")
    newl = tmpl.replace("hyp8-witness-hpdautopf-pfpace2", "hyp8-witness-arb1")
    newl = newl.replace("closure-mc-hpdautopf-pfpace2", "closure-mc-arb1")
    newl = newl.replace("SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc", "SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc_arb1")
    b64l = base64.b64encode(newl.encode()).decode()
    sh("rm -f /tmp/upl.b64; touch /tmp/upl.b64")
    for k in range(0, len(b64l), 1500):
        sh(f"echo -n '{b64l[k:k+1500]}' >> /tmp/upl.b64")
    sh(f"base64 -d /tmp/upl.b64 > {RUN}/launch.sh && chmod +x {RUN}/launch.sh")
    print("launch target check:", sh(f"grep 'BUILD_TARGET' {RUN}/launch.sh")[:90], flush=True)
    print(sh(f"cd {RUN} && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED-$!", timeout=60)[-80:], flush=True)

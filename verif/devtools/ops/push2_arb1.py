import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=120):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

def upload(local, remote, tag):
    data = open(local,'rb').read()
    want = hashlib.md5(data).hexdigest()
    b64 = base64.b64encode(data).decode()
    CH = 1500
    chunks = [b64[k:k+CH] for k in range(0, len(b64), CH)]
    sh("rm -f /tmp/chk_*")
    fails = 0
    for i, chunk in enumerate(chunks):
        ok = False
        for attempt in range(4):
            sh(f"echo -n '{chunk}' > /tmp/chk_{i:04d}")
            out = sh(f"wc -c < /tmp/chk_{i:04d}").strip()
            try: ln = int(out.split()[-1])
            except Exception: ln = -1
            if ln == len(chunk):
                ok = True; break
        if not ok:
            print(f"{tag}: chunk {i} failed", flush=True); fails += 1
    if fails:
        print(f"{tag}: FAILED chunks={fails}", flush=True); return False
    n = len(chunks)
    out = sh(f"cat /tmp/chk_* | base64 -d > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
    got = out.strip().split()[-1] if out.strip() else "none"
    print(f"{tag}:", "MATCH" if got==want else f"MISMATCH got={got[:12]} want={want[:12]}", flush=True)
    sh("rm -f /tmp/chk_*")
    return got == want

CL = "/opt/testharness/src/closure-mc-arb1"
WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
ok = True
ok &= upload(f"{WS}/core/include/g6lc_hyp_pkg.sv", f"{CL}/{WS}/core/include/g6lc_hyp_pkg.sv", "hyp_pkg")
ok &= upload(f"{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", f"{CL}/{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", "mc_cfg")
ok &= upload("verif/regress/remote/hyp8/hyp8-build-harness.sh", f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh", "harness")
print("uploads:", "ALL-OK" if ok else "FAILED", flush=True)
if not ok: raise SystemExit(1)

RUN = "/opt/testharness/runs/hyp8-witness-arb1"
sh(f"mkdir -p {RUN}/output/model")
tmpl = sh("cat /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh")
assert "hyp8-witness-hpdautopf-pfpace2" in tmpl
newl = tmpl.replace("hyp8-witness-hpdautopf-pfpace2", "hyp8-witness-arb1")
newl = newl.replace("closure-mc-hpdautopf-pfpace2", "closure-mc-arb1")
newl = newl.replace("SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc", "SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc_arb1")
open(".devin-tmp/launch_arb1.sh","wb").write(newl.encode())
okl = upload(".devin-tmp/launch_arb1.sh", f"{RUN}/launch.sh", "launch.sh")
if not okl: raise SystemExit(1)
sh(f"chmod +x {RUN}/launch.sh")
print("target:", sh(f"grep 'BUILD_TARGET' {RUN}/launch.sh").strip()[:80], flush=True)
print(sh(f"cd {RUN} && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED-$!", timeout=60)[-60:], flush=True)

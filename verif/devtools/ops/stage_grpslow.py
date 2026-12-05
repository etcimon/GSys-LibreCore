import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=600):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l and "sendmsg" not in l and "Broken" not in l)

SRC = "/opt/testharness/src/closure-mc-robfast"
CL = "/opt/testharness/src/closure-mc-grpslow"
print("clone:", sh(f"test -d {CL} && echo EXISTS || (cp -a {SRC} {CL} && echo CLONED)", timeout=900)[-100:], flush=True)

def upload(local, remote, tag):
    data = open(local,'rb').read()
    want = hashlib.md5(data).hexdigest()
    b64 = base64.b64encode(data).decode()
    CH = 1500
    chunks = [b64[k:k+CH] for k in range(0, len(b64), CH)]
    sh("rm -f /tmp/chk_*")
    for i, chunk in enumerate(chunks):
        for attempt in range(4):
            sh(f"echo -n '{chunk}' > /tmp/chk_{i:04d}")
            out = sh(f"wc -c < /tmp/chk_{i:04d}").strip()
            try: ln = int(out.split()[-1])
            except Exception: ln = -1
            if ln == len(chunk): break
        else:
            print(f"{tag}: chunk {i} failed", flush=True); return False
    out = sh(f"cat /tmp/chk_* | base64 -d > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
    got = out.strip().split()[-1] if out.strip() else "none"
    print(f"{tag}:", "MATCH" if got==want else f"MISMATCH got={got[:12]} want={want[:12]}", flush=True)
    sh("rm -f /tmp/chk_*")
    return got == want

WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
ok1 = upload(f"{WS}/core/ooo/g6lc_ooo_dispatch.sv", f"{CL}/{WS}/core/ooo/g6lc_ooo_dispatch.sv", "dispatch")
ok2 = upload("verif/regress/remote/hyp8/hyp8-build-harness.sh", f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh", "harness")
print("uploads:", "OK" if (ok1 and ok2) else "FAILED", flush=True)
if not (ok1 and ok2): raise SystemExit(1)

RUN = "/opt/testharness/runs/hyp8-witness-grpslow"
sh(f"mkdir -p {RUN}/output/model")
tmpl = sh("cat /opt/testharness/runs/hyp8-witness-arb1/launch.sh")
assert "hyp8-witness-arb1" in tmpl
newl = tmpl.replace("hyp8-witness-arb1", "hyp8-witness-grpslow")
newl = newl.replace("closure-mc-arb1", "closure-mc-grpslow")
newl = newl.replace("g6lc64_hyp8_mc_arb1", "g6lc64_hyp8_mc_grpslow")
b64l = base64.b64encode(newl.encode()).decode()
sh("rm -f /tmp/upl.b64; touch /tmp/upl.b64")
for k in range(0, len(b64l), 1500):
    sh(f"echo -n '{b64l[k:k+1500]}' >> /tmp/upl.b64")
sh(f"base64 -d /tmp/upl.b64 > {RUN}/launch.sh && chmod +x {RUN}/launch.sh")
print("target:", sh(f"grep 'BUILD_TARGET=' {RUN}/launch.sh").strip()[:70], flush=True)
print(sh(f"cd {RUN} && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED", timeout=60)[-30:], flush=True)

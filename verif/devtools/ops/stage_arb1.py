import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=600):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

CL = "/opt/testharness/src/closure-mc-arb1"
print("clone:", sh(f"test -d {CL} && echo EXISTS || (cp -a /opt/testharness/src/closure-mc-hpdautopf-pfpace2 {CL} && echo CLONED)", timeout=600)[-120:], flush=True)

def upload(local, remote, tag):
    data = open(local,'rb').read()
    want = hashlib.md5(data).hexdigest()
    b64 = base64.b64encode(data).decode()
    sh("rm -f /tmp/upx.b64; touch /tmp/upx.b64")
    CH = 3000
    for k in range(0, len(b64), CH):
        sh(f"echo -n '{b64[k:k+CH]}' >> /tmp/upx.b64")
    out = sh(f"base64 -d /tmp/upx.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
    got = out.strip().split()[-1] if out.strip() else "none"
    print(f"{tag}:", "MATCH" if got==want else f"MISMATCH got={got[:12]} want={want[:12]}", flush=True)
    return got == want

WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
ok = True
ok &= upload(f"{WS}/core/include/g6lc_hyp_pkg.sv", f"{CL}/{WS}/core/include/g6lc_hyp_pkg.sv", "hyp_pkg")
ok &= upload(f"{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", f"{CL}/{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", "mc_cfg")
ok &= upload("verif/regress/remote/hyp8/hyp8-build-harness.sh", f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh", "harness")
print("uploads:", "ALL-OK" if ok else "FAILED", flush=True)
if not ok: raise SystemExit(1)

# run dir + launch.sh from the pfpace2 template with target substitution
RUN = "/opt/testharness/runs/hyp8-witness-arb1"
print(sh(f"mkdir -p {RUN}/output/model && echo RUNDIR-OK")[:80], flush=True)
tmpl = sh("cat /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh")
if "hyp8-witness-hpdautopf-pfpace2" not in tmpl:
    print("LAUNCH-TEMPLATE-MISSING", flush=True); raise SystemExit(1)
newl = tmpl.replace("hyp8-witness-hpdautopf-pfpace2", "hyp8-witness-arb1")
newl = newl.replace("closure-mc-hpdautopf-pfpace2", "closure-mc-arb1")
newl = newl.replace("SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc", "SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc_arb1")
b64 = base64.b64encode(newl.encode()).decode()
sh("rm -f /tmp/upl.b64; touch /tmp/upl.b64")
for k in range(0, len(b64), 3000):
    sh(f"echo -n '{b64[k:k+3000]}' >> /tmp/upl.b64")
sh(f"base64 -d /tmp/upl.b64 > {RUN}/launch.sh && chmod +x {RUN}/launch.sh")
print("launch.sh written, verify:", sh(f"grep -c 'mc_arb1' {RUN}/launch.sh")[:40], flush=True)
print(sh(f"cd {RUN} && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED-$!", timeout=60)[-100:], flush=True)

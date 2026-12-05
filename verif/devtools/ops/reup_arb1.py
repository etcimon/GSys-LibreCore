import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=300):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

CL = "/opt/testharness/src/closure-mc-arb1"
WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"

def upload(local, remote, tag):
    data = open(local,'rb').read()
    want = hashlib.md5(data).hexdigest()
    b64 = base64.b64encode(data).decode()
    sh("rm -f /tmp/upx.b64; touch /tmp/upx.b64")
    CH = 1500
    bad = 0
    for k in range(0, len(b64), CH):
        sh(f"echo -n '{b64[k:k+CH]}' >> /tmp/upx.b64")
    # verify b64 length before decode
    ln = sh("wc -c < /tmp/upx.b64").strip().split()[-1] if sh("wc -c < /tmp/upx.b64").strip() else "0"
    print(f"{tag}: b64 len remote={ln} local={len(b64)}", flush=True)
    out = sh(f"base64 -d /tmp/upx.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
    got = out.strip().split()[-1] if out.strip() else "none"
    print(f"{tag}:", "MATCH" if got==want else f"MISMATCH got={got[:12]} want={want[:12]}", flush=True)
    return got == want

ok = True
ok &= upload(f"{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", f"{CL}/{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv", "mc_cfg")
ok &= upload("verif/regress/remote/hyp8/hyp8-build-harness.sh", f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh", "harness")
print("retry:", "ALL-OK" if ok else "FAILED", flush=True)

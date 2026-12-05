import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=300):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)
local = "build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv"
remote = "/opt/testharness/src/closure-mc-hpdautopf-pfpace/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv"
data = open(local,'rb').read()
want = hashlib.md5(data).hexdigest()
b64 = base64.b64encode(data).decode()
for attempt in range(3):
    sh("rm -f /tmp/upw.b64; touch /tmp/upw.b64")
    CH = 3000
    for k in range(0, len(b64), CH):
        sh(f"echo -n '{b64[k:k+CH]}' >> /tmp/upw.b64")
    out = sh(f"wc -c /tmp/upw.b64; base64 -d /tmp/upw.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
    lines = out.strip().splitlines()
    got = lines[-1].strip() if lines else "none"
    print("attempt", attempt, "want", want[:12], "got", got[:12], "MATCH" if got==want else "MISMATCH", lines[0] if lines else "")
    if got == want: break

import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=300):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)
local = "build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hpdcache_ctrl.sv"
remote = "/opt/testharness/src/closure-mc-hpdautopf-pfpace2/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hpdcache_ctrl.sv"
data = open(local,'rb').read()
want = hashlib.md5(data).hexdigest()
print("local md5:", want[:12])
b64 = base64.b64encode(data).decode()
sh("rm -f /tmp/upc.b64; touch /tmp/upc.b64")
CH = 3000
for k in range(0, len(b64), CH):
    sh(f"echo -n '{b64[k:k+CH]}' >> /tmp/upc.b64")
out = sh(f"base64 -d /tmp/upc.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
got = out.strip().split()[-1] if out.strip() else "none"
print("ctrl:", "MATCH" if got==want else f"MISMATCH got={got[:12]}")
# launch script
print("launch prep:", sh("sed 's/pfpace/pfpace2/g' /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace/launch.sh > /tmp/l2.sh 2>/dev/null; mkdir -p /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/output/model; cp /tmp/l2.sh /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh; chmod +x /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh; echo OK")[-60:])

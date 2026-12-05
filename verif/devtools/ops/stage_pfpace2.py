import subprocess, os, hashlib, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=300):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)
# clone pfpace closure -> pfpace2
print("clone:", sh("test -d /opt/testharness/src/closure-mc-hpdautopf-pfpace2 && echo EXISTS || (cp -a /opt/testharness/src/closure-mc-hpdautopf-pfpace /opt/testharness/src/closure-mc-hpdautopf-pfpace2 && echo CLONED)")[-150:])
# patch trainer wrapper (has boundary fix) into workspace tree
local = "build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_wrapper.sv"
remote = "/opt/testharness/src/closure-mc-hpdautopf-pfpace2/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_wrapper.sv"
data = open(local,'rb').read()
want = hashlib.md5(data).hexdigest()
print("local md5:", want[:12])
b64 = base64.b64encode(data).decode()
sh("rm -f /tmp/upw.b64; touch /tmp/upw.b64")
CH = 3000
for k in range(0, len(b64), CH):
    sh(f"echo -n '{b64[k:k+CH]}' >> /tmp/upw.b64")
out = sh(f"base64 -d /tmp/upw.b64 > {remote} 2>/dev/null; md5sum {remote} | cut -c1-32")
got = out.strip().split()[-1] if out.strip() else "none"
print("wrapper:", "MATCH" if got==want else f"MISMATCH got={got[:12]}")

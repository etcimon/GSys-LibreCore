import subprocess, os, hashlib
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=240):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

ENG = "build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride.sv"
WRP = "build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv"
RENG = "/opt/testharness/src/closure-mc-hpdautopf-pfpace/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride.sv"
RWRP = "/opt/testharness/src/closure-mc-hpdautopf-pfpace/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv"

# md5 of locals
for f in (ENG, WRP):
    print(f.split('/')[-1], hashlib.md5(open(f,'rb').read()).hexdigest()[:12])
# clone closure
print("clone:", sh("rm -rf /opt/testharness/src/closure-mc-hpdautopf-pfpace; cp -a /opt/testharness/src/closure-mc-hpdautopf-pftrace /opt/testharness/src/closure-mc-hpdautopf-pfpace && echo CLONED")[-200:])

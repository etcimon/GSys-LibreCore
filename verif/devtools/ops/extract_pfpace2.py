import subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=120):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return [l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l]
L = "/opt/testharness/runs/mc-directed-pfpace2-t1/output/mc_l3_stride_scan.log"
print("=== verdict ===")
for l in sh(f"grep -aE 'SUCCESS|terminated' {L} | head -2 | cut -c1-125"): print(l)
print("=== DECISIVE hit census (hart0 dcache) ===")
for l in sh(f"grep -a 'hpfhit' {L} | grep -a 'gen_core\[0\]' | grep -oE 'cyc=[0-9]+ ldhit=[0-9]+ ldmiss=[0-9]+ pfalloc=[0-9]+'"): print(l)
print("=== engine final ===")
for l in sh(f"grep -a 'final.*gen_core\[0\].*gen_hwpf_stride\[0\]' {L} | grep -oE 'trig=[0-9]+ req=[0-9]+ rsp=[0-9]+ done=[0-9]+ snoopwait=[0-9]+ capwait=[0-9]+'"): print(l)
print("=== trainer final ===")
for l in sh(f"grep -a 'hwpft.*final.*gen_core\[0\]' {L} | grep -oE 'fire=[0-9]+ arm=[0-9]+ disarm=[0-9]+'"): print(l)
print("=== trig positions ===")
for l in sh(f"grep -a hpftrig {L} | grep -oE 'base=[0-9a-f]+ cyc=[0-9]+' | head -24"): print(l)

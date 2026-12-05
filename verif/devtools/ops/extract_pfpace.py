import subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=120):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return [l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l]
L = "/opt/testharness/runs/mc-directed-pfpace-t1/output/mc_l3_stride_scan.log"
print("=== scan verdict ===")
for l in sh(f"grep -aE 'SUCCESS|FAIL|cycles' {L} | grep -avE 'hwpf|cycprog' | head -3 | cut -c1-130"): print(l)
print("=== engine0 census evolution ===")
for l in sh(f"grep -a 'gen_core\[0\].*gen_hwpf_stride\[0\]' {L} | grep -oE 'cyc=[0-9]+ trig=[0-9]+ req=[0-9]+ rsp=[0-9]+ done=[0-9]+ snoopwait=[0-9]+ capwait=[0-9]+' "): print(l)
print("=== trainer evolution ===")
for l in sh(f"grep -a 'hwpft.*gen_core\[0\]' {L} | grep -oE 'cyc=[0-9]+ fire=[0-9]+ fwd=[0-9]+ arm=[0-9]+ disarm=[0-9]+'"): print(l)
print("=== trig positions ===")
for l in sh(f"grep -a hpftrig {L} | grep -oE 'base=[0-9a-fx]+ cyc=[0-9]+' | head -12"): print(l)
print("=== retirement progress (hart0) ===")
for l in sh(f"grep -a 'cycprog' {L} | grep -aoE 'cyc=[0-9]+ hart=0 retired=[0-9]+' | sort -u -t= -k2 -n | head -14"): print(l)

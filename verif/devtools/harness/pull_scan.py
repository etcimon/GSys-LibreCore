import subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=120)
    return [l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l]
D = "/opt/testharness/runs/mc-directed-pftrace-t1/output"
L = f"{D}/mc_l3_stride_scan.log"
print("--- hart0 engine final ---")
for l in sh(f"grep -a 'final.*gen_core\[0\].*gen_hwpf_stride\[0\]' {L} | grep -oE 'cyc=[0-9]+ trig=[0-9]+ req=[0-9]+ rsp=[0-9]+ done=[0-9]+ snoopwait=[0-9]+ capwait=[0-9]+ idle=[0-9]+'"): print(l)
print("--- hart0 trainer final ---")
for l in sh(f"grep -a 'hwpft.*final.*gen_core\[0\]' {L} | grep -oE 'fire=[0-9]+ fwd=[0-9]+ arm=[0-9]+ disarm=[0-9]+'"): print(l)
print("--- scan verdict lines (non-bracketed) ---")
for l in sh(f"grep -avE '^\[|^$' {L} | grep -aiE 'scan|cycle|pass|fail|test' | head -8 | cut -c1-140"): print(l)
print("--- any socw or end-of-test marker ---")
for l in sh(f"grep -aE '\[socw\]|scan_cycles|scancyc|PASS|FAIL' {L} | tail -4 | cut -c1-140"): print(l)

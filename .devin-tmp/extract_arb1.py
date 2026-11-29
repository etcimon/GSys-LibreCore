import subprocess, os, re
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=90):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l and "sendmsg" not in l and "Broken" not in l)

OUT = "/opt/testharness/runs/mc-directed-arb1/output"
print("== run state ==", flush=True)
print(sh(f"ls {OUT}/elf/ 2>/dev/null | head -6").strip()[:200], flush=True)
for t in ["mc_depchain", "mc_aluind", "mc_loadhit"]:
    v = sh(f"grep -h 'SUCCESS\|FAIL\|after' {OUT}/elf/{t}.log 2>/dev/null | tail -1").strip()[:130]
    c = sh(f"grep 'stall-census. final' {OUT}/elf/{t}.log 2>/dev/null | tail -1").strip()[:200]
    print(f"\n== {t} ==\nverdict: {v}\ncensus: {c}", flush=True)
# interpretation vs baseline (serial-t3 on pfpace2 binary):
print("""
== BASELINE (serial-t3 / pfpace2 binary) ==
depchain: 16,658 iter in 1.2M budget = 72cy/iter = ~7.2cy per dependent link
aluind:   20k iter in 540,866cy = 27cy/iter = 2.7cy/instr
loadhit:  hit budget at ipc=0.325

== ATTRIBUTION ==
arb1 removes 1 pipeline register from the IQ arbitration (IqArbStages 2->1).
depchain cy/link drop of ~1cy confirms the take-path staging cost directly.
Less or no drop => the dominant staging is elsewhere (operand-forward /
iss_q / payload-read side) and the next experiment target shifts there.
""", flush=True)

# scan witness (mc-directed-arb1-scan): compare against baseline scan 418,945 / write_read ~296k
print("
== scan witness vs baseline ==")
print("scan:", sh(f"grep -h 'after' /opt/testharness/runs/mc-directed-arb1-scan/output/elf/mc_l3_stride_scan.log 2>/dev/null | tail -1").strip()[-80:], flush=True)
print("write_read:", sh(f"grep -h 'after' /opt/testharness/runs/mc-directed-arb1-scan/output/elf/mc_l2_write_read.log 2>/dev/null | tail -1").strip()[-80:], flush=True)
print("baseline: scan 418,945 (memory-decoupled), write_read ~296k — chain repair predicts scan improvement only if scan cadence is chain-dominated", flush=True)

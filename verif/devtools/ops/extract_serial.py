import subprocess, os, sys, re
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=90):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return [l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l]
base = "/opt/testharness/runs/mc-directed-serial-t3/output"
# iteration/instruction structure per test (from the .S sources):
# depchain: ITER=20000, 8 serial adds + addi + bnez per iter
# aluind:   ITER=20000, 8 independent adds + addi + bnez per iter
# loadhit:  ITER=10000, section1: 8 independent lw + overhead, section2: 8 dependent lw + overhead
ITER_D = 20000; ITER_A = 20000; ITER_L = 10000
out = {}
for t in ['mc_depchain','mc_aluind','mc_loadhit']:
    cyc = sh(f"grep -aoE 'after [0-9]+' {base}/{t}.log 2>/dev/null | head -1 | grep -oE '[0-9]+'")
    cyc = int(cyc[0]) if cyc and cyc[0] else 0
    # stall census for retire count + breakdown
    sc = sh(f"grep -a 'stall-census.*final' {base}/{t}.log 2>/dev/null | grep -a 'hart=0 ' | head -1 | grep -oE 'ret=[0-9]+ ack_cyc=[0-9]+ ack_full=[0-9]+ ipc=[0-9.]+'")
    ni = sh(f"grep -a 'stall-census.*final' {base}/{t}.log 2>/dev/null | grep -a 'hart=0 ' | head -1 | grep -oE 'empty=[0-9]+ .flush [0-9]+. \| notissued ld=[0-9]+ st=[0-9]+ alu=[0-9]+ br=[0-9]+'")
    inf = sh(f"grep -a 'stall-census.*final' {base}/{t}.log 2>/dev/null | grep -a 'hart=0 ' | head -1 | grep -oE 'inflight ld=[0-9]+ st=[0-9]+ alu=[0-9]+ br=[0-9]+'")
    print(f"== {t}: total_cyc={cyc}")
    print("  ", sc[0] if sc else '?')
    print("  ", ni[0] if ni else '?')
    print("  ", inf[0] if inf else '?')
    out[t] = cyc

# analysis
if out.get('mc_depchain') and out.get('mc_aluind'):
    # per-iteration cycle cost; subtract ~equal loop overhead (addi+bnez same in both)
    d = out['mc_depchain']/ITER_D; a = out['mc_aluind']/ITER_A
    print(f"\n== ANALYSIS: depchain {d:.2f} cy/iter ({d/8:.2f} cy per serial add-link incl overhead share)")
    print(f"==           aluind   {a:.2f} cy/iter ({a/10:.2f} cy/instr incl overhead)")
    print(f"==           ratio depchain/aluind per-add: {(d/8)/(a/8):.2f}x")
    print("== interp: ratio ~1 => no dependency serialization; ratio large => wakeup/forwarding latency cap")
if out.get('mc_loadhit'):
    l = out['mc_loadhit']/ITER_L
    print(f"== loadhit {l:.2f} cy/iter (two 8-load sections + overhead)")

"""Extract disp-supply probe verdict from mc-directed-supprobe logs.
Usage: python .devin-tmp/extract_supply_verdict.py
Writes verdict to .devin-tmp/supply_verdict.txt"""
import subprocess, os, re, sys
env = dict(os.environ); env["PYTHONUTF8"]="1"

def fetch(test):
    cmd = f"grep 'disp-supply' /opt/testharness/runs/mc-directed-supprobe/output/{test}.log 2>/dev/null | grep FINAL | head -1"
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=120)
    for l in r.stdout.splitlines():
        if 'disp-supply' in l and 'FINAL' in l:
            return l
    return None

out = []
for test in ["mc_aluflat", "mc_aluunroll"]:
    line = fetch(test)
    if not line:
        out.append(f"{test}: NO DATA")
        continue
    m = re.search(r'cyc=(\d+) capture=(\d+) starve=(\d+) backp=(\d+) grp=(\d+) pend=(\d+) grpv=(\d+) iq=(\d+) rob=(\d+) ren=(\d+) cap2=(\d+) cap1=(\d+)', line)
    if not m:
        out.append(f"{test}: PARSE FAIL: {line[:120]}")
        continue
    cyc,cap,starve,backp,grp,pend,grpv,iq,rob,ren,cap2,cap1 = map(int, m.groups())
    pc = lambda x: 100.0*x/max(1,cyc)
    # throughput cross-check: instr/cy implied by captures
    width = (2*cap2 + cap1)/max(1,cap2+cap1)
    implied = cap*width/max(1,cyc)
    out.append(f"""{test}: cyc={cyc}
  capture {pc(cap):.1f}%  starve {pc(starve):.1f}%  backp {pc(backp):.1f}%  (other {100-pc(cap)-pc(starve)-pc(backp):.1f}%)
  backp attrib: pend {pc(pend):.1f}%  grpv {pc(grpv):.1f}%  iq {pc(iq):.1f}%  rob {pc(rob):.1f}%  ren {pc(ren):.1f}%
  capture width: cap2={cap2} cap1={cap1} (avg {width:.2f})  implied throughput {implied:.3f} instr/cy
  VERDICT: {"SUPPLY-STARVED" if starve > backp and starve > cap else ("IQ-ACCEPTANCE" if grpv > pend and grpv > iq else ("PIPE-LATENCY" if pend > grpv else "MIXED/STRUCTURAL"))}""")

verdict = "\n".join(out) + "\n"
open(".devin-tmp/supply_verdict.txt","w").write(verdict)
print(verdict)
print("VERDICT_WRITTEN")

"""Extract fe-supply probe verdict from mc-directed-fesup logs.
Writes .devin-tmp/fe_verdict.txt with VERDICT_READY marker."""
import subprocess, re, sys

def sh(cmd):
    p = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd],
                       capture_output=True, text=True, timeout=120)
    return p.stdout or ''

out = []
verdicts = []
for test in ['mc_nopstream4', 'mc_nopstream2', 'mc_aluflat']:
    txt = sh(f"grep 'fe-supply' /opt/testharness/runs/mc-directed-fesup/output/{test}.log 2>/dev/null | grep FINAL | head -1")
    m = re.search(r'cyc=(\d+) acc=(\d+) rsp=(\d+) dblk=(\d+) noftq=(\d+) noq=(\d+) holds=(\d+)(?: hlbuf=(\d+) hrsd=(\d+) hfl=(\d+) hrpl=(\d+) hmis=(\d+) hhalt=(\d+))?', txt)
    # cycprog marginal rate
    txt2 = sh(f"grep cycprog /opt/testharness/runs/mc-directed-fesup/output/{test}.log 2>/dev/null | grep -oE 'cyc=[0-9]+ hart=0 retired=[0-9]+'")
    pts = re.findall(r'cyc=(\d+) hart=0 retired=(\d+)', txt2)
    rate = None
    if len(pts) >= 2:
        c1, r1 = int(pts[0][0]), int(pts[0][1])
        c2, r2 = int(pts[-1][0]), int(pts[-1][1])
        if c2 > c1:
            rate = (r2 - r1) / (c2 - c1)
    if not m:
        out.append(f"{test}: NO PROBE DATA")
        continue
    g = m.groups()
    cyc, acc, rsp, dblk, noftq, noq, holds = [int(x) for x in g[:7]]
    if g[7] is not None:
        out.append(f"  holds-split: lbuf={g[7]} rsd={g[8]} fl={g[9]} rpl={g[10]} mis={g[11]} halt={g[12]}")
    blocked = dblk + noftq + noq + holds
    out.append(f"{test}: cyc={cyc} acc={acc} rsp={rsp} dblk={dblk} noftq={noftq} noq={noq} holds={holds} rate={rate}")
    out.append(f"  windows/cy={acc/max(cyc,1):.4f} rsp/cy={rsp/max(cyc,1):.4f} acc-period={cyc/max(acc,1):.2f}cy")
    if blocked > 0:
        out.append(f"  blocked-share: dblk={dblk/blocked:.2f} noftq={noftq/blocked:.2f} noq={noq/blocked:.2f} holds={holds/blocked:.2f}")
        dom = max([('DBLK(icache-fsm)', dblk), ('NOFTQ(speculation)', noftq), ('NOQ(queue-bp)', noq), ('HOLDS(lbuf/misc)', holds)], key=lambda t: t[1])
        verdicts.append(f"{test}: dominant={dom[0]}")
    else:
        verdicts.append(f"{test}: no blocking — fully demand-limited")

out.append("")
out.extend(verdicts)
out.append("")
out.append("VERDICT_READY")
open('.devin-tmp/fe_verdict.txt', 'w').write('\n'.join(out) + '\n')
print('\n'.join(out))

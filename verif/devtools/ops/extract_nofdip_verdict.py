"""Extract nofdip verdict: compare streaming rates vs baseline.
Writes .devin-tmp/nofdip_verdict.txt with VERDICT_READY marker."""
import subprocess, re

def sh(cmd):
    p = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd, '--allow-overlap'],
                       capture_output=True, text=True, timeout=120)
    return p.stdout or ''

BASELINE = {'mc_nopstream4': 0.647, 'mc_aluflat': 0.644}
out = []
for test in ['mc_nopstream4', 'mc_aluflat']:
    txt = sh(f"grep cycprog /opt/testharness/runs/mc-directed-nofdip/output/{test}.log 2>/dev/null | grep -oE 'cyc=[0-9]+ hart=0 retired=[0-9]+'")
    pts = re.findall(r'cyc=(\d+) hart=0 retired=(\d+)', txt)
    if len(pts) < 2:
        out.append(f"{test}: insufficient data ({len(pts)} pts)")
        continue
    c1, r1 = int(pts[0][0]), int(pts[0][1])
    c2, r2 = int(pts[-1][0]), int(pts[-1][1])
    rate = (r2 - r1) / (c2 - c1) if c2 > c1 else 0
    base = BASELINE.get(test, 0.64)
    ratio = rate / base if base else 0
    verdict = "FDIP-AMPLIFIER-CONFIRMED" if ratio > 1.25 else ("FDIP-EXONERATED" if ratio < 1.1 else "PARTIAL")
    out.append(f"{test}: rate={rate:.4f} baseline={base} ratio={ratio:.2f} => {verdict}")
    # also pull the probe final if present
    fe = sh(f"grep 'fe-supply' /opt/testharness/runs/mc-directed-nofdip/output/{test}.log 2>/dev/null | grep FINAL | head -1")
    m = re.search(r'dblk=(\d+) noftq=(\d+) noq=(\d+) holds=(\d+)', fe)
    if m:
        out.append(f"  probe: dblk={m.group(1)} noftq={m.group(2)} noq={m.group(3)} holds={m.group(4)}")

out.append("")
out.append("VERDICT_READY")
open('.devin-tmp/nofdip_verdict.txt', 'w').write('\n'.join(out) + '\n')
print('\n'.join(out))

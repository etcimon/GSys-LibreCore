"""Watch for hyp8-witness-atrans binary completion, run directed suite, extract verdict."""
import sys, os, time, subprocess, re

TAG_MODEL = 'hyp8-witness-atrans'
TAG_DIR = 'mc-directed-atrans'
TESTS = 'mc_nopstream4 mc_nopstream2 mc_aluflat mc_aluunroll'

def sh(cmd):
    p = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd, '--allow-overlap'],
                       capture_output=True, text=True, timeout=120)
    return p.stdout or ''

def binary_ready():
    try:
        return 'RDY' in sh(f"test -x /opt/testharness/runs/{TAG_MODEL}/output/model/Variane_testharness && echo RDY")
    except Exception:
        return False

def extract():
    out = [f"=== {TAG_DIR} ({TAG_MODEL}) ==="]
    for test in TESTS.split():
        txt = sh(f"grep -E 'fe-supply.*FINAL|disp-supply.*FINAL' /opt/testharness/runs/{TAG_DIR}/output/{test}.log 2>/dev/null | head -2")
        txt2 = sh(f"grep cycprog /opt/testharness/runs/{TAG_DIR}/output/{test}.log 2>/dev/null | grep -oE 'cyc=[0-9]+ hart=0 retired=[0-9]+'")
        pts = re.findall(r'cyc=(\d+) hart=0 retired=(\d+)', txt2)
        rate = None
        if len(pts) >= 2:
            c1, r1 = int(pts[1 if len(pts) > 2 else 0][0]), int(pts[1 if len(pts) > 2 else 0][1])
            c2, r2 = int(pts[-1][0]), int(pts[-1][1])
            if c2 > c1:
                rate = (r2 - r1) / (c2 - c1)
        out.append(f"\n--- {test} (marginal_ipc={rate if rate is None else round(rate,4)}) ---")
        mfe = re.search(r'\[fe-supply\] FINAL cyc=(\d+) acc=(\d+) rsp=(\d+) dblk=(\d+) noftq=(\d+) noq=(\d+) holds=(\d+)', txt)
        if mfe:
            cyc, acc, rsp, dblk, noftq, noq, holds = [int(x) for x in mfe.groups()]
            out.append(f"  FE: cyc={cyc} acc={acc} rsp={rsp} dblk={dblk} noftq={noftq} noq={noq} holds={holds}")
            out.append(f"      acc-period={cyc/max(acc,1):.3f}cy win/cy={acc/max(cyc,1):.4f} dblk_share={dblk/max(cyc,1):.3f}")
        md = re.search(r'\[disp-supply\] FINAL cyc=(\d+) capture=(\d+) starve=(\d+) backp=(\d+) grp=(\d+) pend=(\d+) grpv=(\d+) iq=(\d+) rob=(\d+) ren=(\d+) cap2=(\d+) cap1=(\d+)', txt)
        if md:
            cyc, cap, stv, bp, grp, pend, grpv, iq, rob, ren, c2, c1 = [int(x) for x in md.groups()]
            out.append(f"  DISP: cap={cap} (period={cyc/max(cap,1):.2f}cy) starve={stv} pend={pend} grpv={grpv} iq={iq} rob={rob} ren={ren} cap8={c2} cap<8={c1}")
        if not mfe and not md:
            out.append("  NO PROBE DATA")
    out.append("\nVERDICT_READY")
    with open('.devin-tmp/atrans_verdict.txt', 'w') as f:
        f.write('\n'.join(out) + '\n')
    print('\n'.join(out), flush=True)

print("atrans watcher armed", flush=True)
for i in range(240):
    if binary_ready():
        print("ATRANS BINARY READY — launching directed suite", flush=True)
        time.sleep(5)
        r = subprocess.run(
            ['python', '.devin-tmp/run_directed_model.py', TAG_MODEL, TAG_DIR, TESTS],
            stdout=open('.devin-tmp/auto_atrans_measure.log', 'w'),
            stderr=subprocess.STDOUT)
        print(f"DIRECTED SUITE DONE rc={r.returncode}", flush=True)
        extract()
        break
    time.sleep(60)
print("ATRANS WATCHER DONE", flush=True)

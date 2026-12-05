"""Watch hyp8-witness-final: build liveness watchdog + binary-ready directed suite + verdict extraction.
Death signature: no binary AND no live worker processes AND build.log not growing."""
import sys, os, time, subprocess, re

TAG_MODEL = 'hyp8-witness-final'
TAG_DIR = 'mc-directed-final'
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

def build_alive():
    """(binary, live_workers, log_size)"""
    txt = sh(f"test -x /opt/testharness/runs/{TAG_MODEL}/output/model/Variane_testharness && echo RDY; "
             f"ps -eo stat,cmd | grep -E '{TAG_MODEL}|closure-mc-final' | grep -vE 'grep|^(STAT|T|TN)' | grep -vE '^T' | wc -l; "
             f"stat -c %s /opt/testharness/runs/{TAG_MODEL}/output/model/build.log 2>/dev/null || echo 0")
    lines = txt.splitlines()
    rdy = any('RDY' in l for l in lines)
    nums = []
    for l in lines:
        l = l.strip()
        if l.isdigit():
            nums.append(int(l))
    workers = nums[0] if len(nums) > 0 else 0
    size = nums[1] if len(nums) > 1 else 0
    return rdy, workers, size

def extract():
    out = [f"=== {TAG_DIR} ({TAG_MODEL}) — FINAL NETLIST (9a5ce6e87, default mc target, no arb1) ==="]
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
    with open('.devin-tmp/final_verdict.txt', 'w') as f:
        f.write('\n'.join(out) + '\n')
    print('\n'.join(out), flush=True)

print("final watcher armed", flush=True)
stall = 0
lastsize = -1
relaunches = 0
measured = False
for i in range(400):  # ~20h at 3min/poll
    try:
        rdy, workers, size = build_alive()
    except Exception:
        time.sleep(180)
        continue
    if rdy and not measured:
        print("FINAL BINARY READY — launching directed suite", flush=True)
        time.sleep(5)
        r = subprocess.run(
            ['python', '.devin-tmp/run_directed_model.py', TAG_MODEL, TAG_DIR, TESTS],
            stdout=open('.devin-tmp/auto_final_measure.log', 'w'),
            stderr=subprocess.STDOUT)
        print(f"DIRECTED SUITE DONE rc={r.returncode}", flush=True)
        extract()
        measured = True
        break
    if rdy:
        break
    # watchdog: death = no workers AND log not growing
    if workers == 0:
        if size == lastsize and size > 0:
            stall += 1
        else:
            stall = 0
        if stall >= 2:
            if relaunches >= 3:
                print("FINAL build DEAD after 3 relaunches — giving up", flush=True)
                break
            print(f"FINAL build dead (no workers, log stalled at {size}B) — relaunch #{relaunches+1}", flush=True)
            sh(f"cd /opt/testharness/runs/{TAG_MODEL} && (setsid nohup bash launch.sh >/dev/null 2>&1 </dev/null &) && echo relaunched")
            relaunches += 1
            stall = 0
            lastsize = -1
            time.sleep(180)
            continue
    else:
        stall = 0
    lastsize = size
    if i % 20 == 0:
        print(f"poll {i}: workers={workers} logsize={size}", flush=True)
    time.sleep(180)
print("FINAL WATCHER DONE", flush=True)

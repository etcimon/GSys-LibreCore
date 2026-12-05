import subprocess, sys, time, os, json
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT = 'hyp8-integ-poshead-miswrap'
DTAG = 'mc-nonwrap-poshead-fix-t1'
WTAG = 'hyp8-bootwitness-miswrap-1cpu'
FWSHA = '46f7fbe3e10e0f1a55c62ddb58fd114b8e207cb1d65a83a8f69c5bddf7e43efc'
TOHOST = '0x80041730'
BUDGET = '200000000'
DEADLINE = time.time() + 8*3600

print(f'MISWRAP_CHAIN waiting build {INT}', flush=True)
r = th.Remote(th.HOST)
r.start_master()
try:
    while time.time() < DEADLINE:
        q = (f"test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && "
             f"test -f /opt/testharness/runs/{INT}/output/results.json && echo RDY || echo WAIT")
        p = r.run(q, check=False, capture=True, timeout=25)
        st = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        print(f'MISWRAP_CHAIN build_state={st}', flush=True)
        if st == 'RDY':
            break
        time.sleep(180)
    else:
        print('MISWRAP_CHAIN timeout waiting build', flush=True)
        raise SystemExit(2)
finally:
    try: r.close()
    except Exception: pass

cmd = ['python3', '.devin-tmp/run_directed_model.py', INT, DTAG,
       'mc_zicclsm_nonwrap_probe mc_zicclsm_ooo_overlap']
print('MISWRAP_CHAIN launching directed:', ' '.join(cmd), flush=True)
cp = subprocess.run(cmd, cwd=os.getcwd(), check=False)
print(f'MISWRAP_CHAIN directed_rc={cp.returncode}', flush=True)

cp_ing = subprocess.run(['python3', '.devin-tmp/ingest_mc_tag.py', '--force', DTAG],
                        cwd=os.getcwd(), check=False)
print(f'MISWRAP_CHAIN ingest_rc={cp_ing.returncode}', flush=True)

# Read the authoritative per-test summary before deciding whether the boot gate is open.
r = th.Remote(th.HOST)
r.start_master()
try:
    p = r.run(f"cat /opt/testharness/runs/{DTAG}/output/mc-directed-results.json 2>/dev/null",
              check=False, capture=True, timeout=30)
    summary = json.loads(p.stdout) if p.stdout.strip() else {'tests': {}}
finally:
    try: r.close()
    except Exception: pass
probe = summary.get('tests', {}).get('mc_zicclsm_nonwrap_probe', {})
overlap = summary.get('tests', {}).get('mc_zicclsm_ooo_overlap', {})
print('MISWRAP_CHAIN probe=' + json.dumps(probe, sort_keys=True), flush=True)
print('MISWRAP_CHAIN overlap=' + json.dumps(overlap, sort_keys=True), flush=True)
if probe.get('state') != 'pass' or overlap.get('state') != 'pass':
    print('MISWRAP_CHAIN gate_closed: directed gate not clean; boot witness not launched', flush=True)
    raise SystemExit(1)

plus = (f'+time_out={BUDGET} +rvfi_notrace +core_notrace +smt_progress '
        '+smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats')
cmd = ['python3', 'verif/regress/remote/testharness_proxy.py', '--timeout', '0', 'py',
       '--tag', WTAG, '--threads', '1',
       '--env', 'HYP8_ALLOW_OVERLAP=1',
       '--env', f'HYP8_INT_TAG={INT}',
       '--env', f'HYP8_FW_SHA256={FWSHA}',
       '--env', f'HYP8_TOHOST={TOHOST}',
       '--env', f'HYP8_MAX_CYCLES={BUDGET}',
       '--env', f'HYP8_PLUSARGS={plus}',
       'verif/regress/remote/run_hyp8_witness.py']
print('MISWRAP_CHAIN launching boot witness:', ' '.join(cmd), flush=True)
cpw = subprocess.run(cmd, cwd=os.getcwd(), check=False)
print(f'MISWRAP_CHAIN witness_launch_rc={cpw.returncode}', flush=True)
print('MISWRAP_CHAIN done', flush=True)
raise SystemExit(cpw.returncode)

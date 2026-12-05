import subprocess, sys, time, os
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT = 'hyp8-integ-poshead'
WIT = 'hyp8-bootwitness-poshead'
DEADLINE = time.time() + 10*3600
print(f'AUTO_BOOT_WAIT {INT}', flush=True)
r = th.Remote(th.HOST)
r.start_master()
try:
    while time.time() < DEADLINE:
        try:
            p = r.run(f"test -f /opt/testharness/runs/{INT}/output/results.json && echo RDY || echo WAIT",
                      check=False, capture=True, timeout=20)
            st = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        except BaseException:
            st = 'SSH_WAIT'
        print(f'AUTO_BOOT_STATE {st}', flush=True)
        if st == 'RDY':
            # fast regression first: the minutes-scale repro test
            subprocess.run([
                'python3', '.devin-tmp/run_directed_model.py', INT,
                'mc-l3scan-poshead-t1', 'mc_l3_stride_scan'],
                cwd=os.getcwd(), check=False)
            cp = subprocess.run([
                'python3', 'verif/regress/remote/testharness_proxy.py', '--timeout', '0', 'py',
                '--tag', WIT, '--threads', '1',
                '--env', 'HYP8_ALLOW_OVERLAP=1',
                '--env', f'HYP8_INT_TAG={INT}',
                '--env', 'HYP8_FW_SHA256=04f3b24b2320987a783bafaad9cd276b121362a815b37fd633552c9fe081631b',
                '--env', 'HYP8_TOHOST=0x80041730',
                '--env', 'HYP8_MAX_CYCLES=2000000',
                '--env', 'HYP8_PLUSARGS=+time_out=2000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
                'verif/regress/remote/run_hyp8_witness.py'],
                cwd=os.getcwd(), check=False)
            print(f'AUTO_BOOT_LAUNCH rc={cp.returncode}', flush=True)
            cp2 = subprocess.run(['python3', '.devin-tmp/ingest_mc_tag.py', '--force', WIT],
                                 cwd=os.getcwd(), check=False)
            print(f'AUTO_BOOT_INGEST rc={cp2.returncode}', flush=True)
            raise SystemExit(cp.returncode or cp2.returncode)
        time.sleep(120)
finally:
    try: r.close()
    except Exception: pass
print('AUTO_BOOT_TIMEOUT', flush=True)

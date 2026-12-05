import sys, time, subprocess
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

WAIT_INT = 'hyp8-witness-l3pf4xpgq'
DEADLINE = time.time() + 180*60
print(f'AUTO_BUILD_XPGQR_WAIT {WAIT_INT}', flush=True)
r = th.Remote(th.HOST)
r.start_master()
try:
    while time.time() < DEADLINE:
        try:
            p = r.run(f'test -x /opt/testharness/runs/{WAIT_INT}/output/model/Variane_testharness && echo READY || echo WAIT', check=False, capture=True, timeout=20)
            state = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        except BaseException as e:
            state = 'SSH_WAIT'
            print(f'AUTO_BUILD_XPGQR_SSH_ERR {type(e).__name__}: {e}', flush=True)
        print(f'AUTO_BUILD_XPGQR_STATE {state}', flush=True)
        if state == 'READY':
            cmd = ['python3', '.devin-tmp/prepare_launch_witness_l3pf4xpgqr.py']
            print('AUTO_BUILD_XPGQR_LAUNCH', ' '.join(cmd), flush=True)
            cp = subprocess.run(cmd, cwd='/mnt/e/cva6', check=False)
            print(f'AUTO_BUILD_XPGQR_DONE rc={cp.returncode}', flush=True)
            raise SystemExit(cp.returncode)
        time.sleep(60)
finally:
    try: r.close()
    except Exception: pass
print('AUTO_BUILD_XPGQR_TIMEOUT', flush=True)
raise SystemExit(2)

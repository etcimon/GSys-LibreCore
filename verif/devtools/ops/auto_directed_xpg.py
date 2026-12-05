import sys, time, subprocess
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT = sys.argv[1] if len(sys.argv) > 1 else 'hyp8-witness-l3pf4xpg'
TAG = sys.argv[2] if len(sys.argv) > 2 else 'mc-directed-l3pf4xpg-t1'
TESTS = sys.argv[3] if len(sys.argv) > 3 else 'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'
DEADLINE = time.time() + 100*60
print(f'AUTO_WAIT {INT} -> {TAG} tests={TESTS}', flush=True)
r = th.Remote(th.HOST)
r.start_master()
try:
    while time.time() < DEADLINE:
        try:
            p = r.run(f'test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && echo READY || echo WAIT', check=False, capture=True, timeout=20)
            state = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        except BaseException as e:
            state = 'SSH_WAIT'
            print(f'AUTO_SSH_ERR {type(e).__name__}: {e}', flush=True)
        print(f'AUTO_STATE {INT} {state}', flush=True)
        if state == 'READY':
            cmd = ['python3', '.devin-tmp/run_directed_model.py', INT, TAG, TESTS]
            print('AUTO_LAUNCH', ' '.join(cmd), flush=True)
            cp = subprocess.run(cmd, cwd='/mnt/e/cva6', check=False)
            print(f'AUTO_DONE rc={cp.returncode}', flush=True)
            raise SystemExit(cp.returncode)
        time.sleep(25)
finally:
    try:
        r.close()
    except Exception:
        pass
print('AUTO_TIMEOUT', flush=True)
raise SystemExit(2)

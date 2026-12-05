import sys, time, subprocess, os
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT = sys.argv[1] if len(sys.argv) > 1 else 'hyp8-witness-l3pf-wfifo'
TAG = sys.argv[2] if len(sys.argv) > 2 else 'mc-directed-wfifo-t1'
TESTS = sys.argv[3] if len(sys.argv) > 3 else 'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'
DEADLINE = time.time() + 180*60
print(f'AUTO_WAIT {INT} -> {TAG} tests={TESTS}', flush=True)
while time.time() < DEADLINE:
    os.environ.pop('SSH_AUTH_SOCK', None)
    os.environ.pop('SSH_AGENT_PID', None)
    try:
        r = th.Remote(th.HOST)
        r.start_master()
        try:
            p = r.run(f'test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && echo READY || echo WAIT', check=False, capture=True, timeout=20)
            state = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        finally:
            r.close()
    except BaseException as e:
        state = 'SSH_WAIT'
        print(f'AUTO_SSH_ERR {type(e).__name__}: {e}', flush=True)
    print(f'AUTO_STATE {INT} {state}', flush=True)
    if state == 'READY':
        cmd = ['python' if os.name == 'nt' else 'python3', '.devin-tmp/run_directed_model.py', INT, TAG, TESTS]
        print('AUTO_LAUNCH', ' '.join(cmd), flush=True)
        child_env = dict(os.environ)
        child_env.pop('SSH_AUTH_SOCK', None)
        child_env.pop('SSH_AGENT_PID', None)
        cp = subprocess.run(cmd, cwd=os.getcwd(), check=False, env=child_env)
        print(f'AUTO_DONE rc={cp.returncode}', flush=True)
        raise SystemExit(cp.returncode)
    time.sleep(25)
print('AUTO_TIMEOUT', flush=True)
raise SystemExit(2)

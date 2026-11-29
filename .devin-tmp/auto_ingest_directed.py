import sys, time, subprocess, os
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG = sys.argv[1]
DEADLINE = time.time() + 360*60
print(f'AUTO_INGEST_WAIT {TAG}', flush=True)
r = th.Remote(th.HOST)
r.start_master()
try:
    while time.time() < DEADLINE:
        try:
            script = (
                f"if test -f /opt/testharness/runs/{TAG}/output/mc-directed-results.json; then "
                f"if pgrep -f '/opt/testharness/runs/{TAG}/scripts/[r]un_hyp8_mc_directed.py' >/dev/null; then echo RUNNING; else echo DONE; fi; "
                "else echo WAIT; fi"
            )
            p = r.run(script, check=False, capture=True, timeout=20)
            state = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
        except BaseException as e:
            state = 'SSH_WAIT'
            print(f'AUTO_INGEST_SSH_ERR {type(e).__name__}: {e}', flush=True)
        print(f'AUTO_INGEST_STATE {TAG} {state}', flush=True)
        if state == 'DONE':
            cmd = ['python' if os.name == 'nt' else 'python3', '.devin-tmp/ingest_mc_tag.py', '--force', TAG]
            print('AUTO_INGEST_LAUNCH', ' '.join(cmd), flush=True)
            cp = subprocess.run(cmd, cwd=os.getcwd(), check=False)
            print(f'AUTO_INGEST_DONE {TAG} rc={cp.returncode}', flush=True)
            raise SystemExit(cp.returncode)
        time.sleep(30)
finally:
    try:
        r.close()
    except Exception:
        pass
try:
    p = r.run(f"test -f /opt/testharness/runs/{TAG}/output/mc-directed-results.json && ! pgrep -f '/opt/testharness/runs/{TAG}/scripts/[r]un_hyp8_mc_directed.py' >/dev/null && echo INGESTABLE || echo GONE", check=False, capture=True, timeout=20)
    fin = (p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else 'GONE'
except BaseException:
    fin = 'GONE'
if fin == 'INGESTABLE':
    cmd = ['python' if os.name == 'nt' else 'python3', '.devin-tmp/ingest_mc_tag.py', '--force', TAG]
    print('AUTO_INGEST_TIMEOUT_INGEST', ' '.join(cmd), flush=True)
    cp = subprocess.run(cmd, cwd=os.getcwd(), check=False)
    print(f'AUTO_INGEST_DONE {TAG} rc={cp.returncode}', flush=True)
    raise SystemExit(cp.returncode)
print(f'AUTO_INGEST_TIMEOUT {TAG}', flush=True)
raise SystemExit(2)

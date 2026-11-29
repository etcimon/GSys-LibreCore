"""Watch for hyp8-witness-fesup binary completion, then fire directed measurements."""
import sys, os, time, subprocess
sys.path.insert(0, 'verif/regress/remote')
os.environ.pop('SSH_AUTH_SOCK', None); os.environ.pop('SSH_AGENT_PID', None)
import testharness_proxy as th

def binary_ready():
    try:
        p = subprocess.run(
            ['python', 'verif/regress/remote/testharness_proxy.py', 'shell',
             'ls /opt/testharness/runs/hyp8-witness-fesup/output/model/Variane_testharness 2>/dev/null && echo RDY'],
            capture_output=True, text=True, timeout=90)
        return 'RDY' in (p.stdout or '')
    except Exception:
        return False

print("fesup watcher armed", flush=True)
for i in range(240):  # up to 4h
    if binary_ready():
        print("BINARY READY — launching measurements", flush=True)
        time.sleep(10)
        subprocess.Popen(
            ['python', '.devin-tmp/run_directed_model.py', 'hyp8-witness-fesup', 'mc-directed-fesup',
             'mc_nopstream4', 'mc_nopstream2', 'mc_aluflat'],
            stdout=open('.devin-tmp/auto_fesup_measure.log', 'w'),
            stderr=subprocess.STDOUT)
        print("MEASUREMENT LAUNCHED", flush=True)
        break
    time.sleep(60)
print("WATCHER DONE", flush=True)

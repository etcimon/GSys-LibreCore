"""Watch for hyp8-witness-nofdip binary, fire measurements."""
import sys, os, time, subprocess

def binary_ready():
    try:
        p = subprocess.run(
            ['python', 'verif/regress/remote/testharness_proxy.py', 'shell',
             'ls /opt/testharness/runs/hyp8-witness-nofdip/output/model/Variane_testharness 2>/dev/null && echo RDY', '--allow-overlap'],
            capture_output=True, text=True, timeout=90)
        return 'RDY' in (p.stdout or '')
    except Exception:
        return False

print("nofdip watcher armed", flush=True)
for i in range(240):
    if binary_ready():
        print("BINARY READY — launching measurements", flush=True)
        time.sleep(10)
        subprocess.Popen(
            ['python', '.devin-tmp/run_directed_model.py', 'hyp8-witness-nofdip', 'mc-directed-nofdip',
             'mc_nopstream4', 'mc_aluflat'],
            stdout=open('.devin-tmp/auto_nofdip_measure.log', 'w'),
            stderr=subprocess.STDOUT)
        print("MEASUREMENT LAUNCHED", flush=True)
        break
    time.sleep(60)
print("WATCHER DONE", flush=True)

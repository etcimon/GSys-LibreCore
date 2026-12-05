"""Wait for mc-directed-fesup measurements, then extract the fe-supply verdict."""
import sys, os, time, subprocess
sys.path.insert(0, 'verif/regress/remote')

def probe_done():
    try:
        p = subprocess.run(
            ['python', 'verif/regress/remote/testharness_proxy.py', 'shell',
             'ls /opt/testharness/runs/mc-directed-fesup/output/mc-directed-results.json 2>/dev/null && echo RDY'],
            capture_output=True, text=True, timeout=90)
        return 'RDY' in (p.stdout or '')
    except Exception:
        return False

print("fesup extractor armed", flush=True)
for i in range(240):
    if probe_done():
        print("measurements done — extracting", flush=True)
        time.sleep(5)
        subprocess.run(['python', '.devin-tmp/extract_fe_verdict.py'],
                       stdout=open('.devin-tmp/fe_extract.log', 'w'), stderr=subprocess.STDOUT)
        print("EXTRACTION DONE", flush=True)
        break
    time.sleep(60)
print("EXTRACTOR DONE", flush=True)

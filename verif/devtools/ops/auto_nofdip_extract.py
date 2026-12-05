"""Wait for nofdip measurements then extract verdict."""
import sys, time, subprocess

def done():
    try:
        p = subprocess.run(
            ['python', 'verif/regress/remote/testharness_proxy.py', 'shell',
             'ls /opt/testharness/runs/mc-directed-nofdip/output/mc-directed-results.json 2>/dev/null && echo RDY', '--allow-overlap'],
            capture_output=True, text=True, timeout=90)
        return 'RDY' in (p.stdout or '')
    except Exception:
        return False

print("nofdip extractor armed", flush=True)
for i in range(240):
    if done():
        time.sleep(5)
        subprocess.run(['python', '.devin-tmp/extract_nofdip_verdict.py'],
                       stdout=open('.devin-tmp/nofdip_extract.log', 'w'), stderr=subprocess.STDOUT)
        print("EXTRACTION DONE", flush=True)
        break
    time.sleep(60)
print("EXTRACTOR DONE", flush=True)

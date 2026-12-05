import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run(r'''echo BUILD; ls /opt/testharness/runs/hyp8-integ-poshead-tidguard/output 2>/dev/null | head; cat /opt/testharness/runs/hyp8-integ-poshead-tidguard/output/results.json 2>/dev/null | head -30; for f in /opt/testharness/runs/hyp8-integ-poshead-tidguard/output/lint-*.log; do [ -f "$f" ] && echo $(basename $f):$(tail -3 "$f" | tr '\n' '|'); done; echo LD; tail -c 3000 /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log 2>/dev/null | grep -o 'c=[0-9]*' | tail -1; ls -l /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/fault_window.ld 2>/dev/null''',check=False,capture=True,timeout=30)
 print(p.stdout[-6000:])
finally:r.close()

import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run(r'''echo BUILD_FILES; find /opt/testharness/runs/hyp8-integ-poshead-tidguard/output -maxdepth 2 -type f 2>/dev/null | head -20; echo BUILD_LOG; for f in /opt/testharness/runs/hyp8-integ-poshead-tidguard/output/*.log; do [ -f "$f" ] && tail -25 "$f"; done 2>/dev/null; echo RESULTS; cat /opt/testharness/runs/hyp8-integ-poshead-tidguard/output/results.json 2>/dev/null; echo LD_DONE; ls -l /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/fault_window* 2>/dev/null; cat /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/fault_window.done 2>/dev/null; echo LD_TAIL; tail -c 3000 /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log 2>/dev/null | grep -o 'c=[0-9]*' | tail -1; echo PROC; ps aux | grep -E 'hyp8-bootwitness-squashfix3-ldtrace|run-hyp8' | grep -v grep | head -8''',check=False,capture=True,timeout=30)
 print(p.stdout[-12000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()

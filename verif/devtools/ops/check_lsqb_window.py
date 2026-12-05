import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 path='/opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log'
 cmd=f"echo LSQB_COUNT; grep -c '\[lsqb\]' {path} 2>/dev/null; echo MAXT; tail -2000 {path} 2>/dev/null | tr '\r' '\n' | sed -n 's/.*t=\([0-9][0-9]*\).*/\1/p' | sort -n | tail -1; echo FIRSTLSQB; grep '\[lsqb' {path} 2>/dev/null | head -10"
 p=r.run(cmd,check=False,capture=True,timeout=40)
 print(p.stdout[-5000:])
finally:r.close()

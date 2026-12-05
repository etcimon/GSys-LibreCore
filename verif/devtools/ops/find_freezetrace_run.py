import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="ls -lt /opt/testharness/runs | head -30; echo PROCS; ps auxww | grep -E 'freezetrace|56500000|56100000|55700000' | grep -v grep"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-10000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()

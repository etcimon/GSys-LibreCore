import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo BEFORE; ps -eo pid,args | grep 'hyp8-integ-poshead-squashfix2[x]' | head -20; pkill -f 'hyp8-integ-poshead-squashfix2[x]' 2>/dev/null || true; sleep 1; echo AFTER; ps -eo pid,args | grep 'hyp8-integ-poshead-squashfix2[x]' | head -20"
 p=r.run(cmd,check=False,capture=True,timeout=20)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()

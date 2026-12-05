import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("ps -eo pid,pcpu,etime,cmd --sort=-pcpu | head -18; echo BUILDPROCS; ps auxww | grep -E 'hyp8-integ-poshead-lbypkill|Vg6lc|g\+\+' | grep -v grep | head -20",check=False,capture=True,timeout=25)
 print(p.stdout[-7000:])
finally:r.close()

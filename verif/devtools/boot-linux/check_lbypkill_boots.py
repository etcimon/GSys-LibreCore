import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''for tag in hyp8-bootwitness-lbypkill-1cpu hyp8-bootwitness-lbypkill-long1; do echo ===$tag; tail -3000 /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null | tr '\r' '\n' | grep -E '\[cycprog\]|Linux version|Memory:|Oops|Kernel panic|FAILED|%Error' | tail -5; done
echo PROCS; ps -eo pid,etime,pcpu,cmd | grep 'hyp8-integ-poshead-lbypkill/output/model/Variane_testharness' | grep -v grep | head -8'''
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-7000:])
finally:r.close()

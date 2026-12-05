import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''echo BEFORE; ps -eo pid,etime,pcpu,cmd | grep 'hyp8-integ-poshead-sfencefix/output/model/Variane_testharness' | grep -v grep || true
pkill -f 'hyp8-integ-poshead-sfencefix/output/model/Variane_testharness' || true
sleep 1
echo AFTER; ps -eo pid,etime,pcpu,cmd | grep 'hyp8-integ-poshead-sfencefix/output/model/Variane_testharness' | grep -v grep || true
echo LBYBOOT; ps -eo pid,etime,pcpu,cmd | grep 'hyp8-integ-poshead-lbypkill/output/model/Variane_testharness' | grep -v grep | head -5
tail -2000 /opt/testharness/runs/hyp8-bootwitness-lbypkill-1cpu/output/run-hyp8.log 2>/dev/null | tr '\r' '\n' | grep '\[cycprog\]' | tail -3'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-8000:])
finally:r.close()

import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='for t in hyp8-bootwitness-iqkill-fasttime hyp8-bootwitness-iqkill-canonical400; do echo ==== $t; cat /opt/testharness/runs/$t/output/witness.json 2>/dev/null | grep -E "\"pid\"|elfSha|budget"; tail -5 /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null; wc -c /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done; echo PS; ps -eo pid,stat,etime,pcpu,cmd | grep Variane_testharness | grep -v grep'
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()

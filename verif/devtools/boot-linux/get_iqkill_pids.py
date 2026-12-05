import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='for t in hyp8-bootwitness-iqkill-1cpu hyp8-bootwitness-iqkill-long1; do echo ==== $t; cat /opt/testharness/runs/$t/output/witness.json 2>/dev/null | grep -E "\"pid\"|budget"; done; ps -eo pid,stat,etime,cmd | grep -E "Variane_testharness|watch_iqkill" | grep -v grep'
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout)
r.close()

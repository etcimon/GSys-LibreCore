import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''
echo ERR; grep -E '%Error|ASSERT|UNEXPECTED|Oops|panic|hang|stall.*(be|lsu|mem|rob)|LSQ|WFI' /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log 2>/dev/null | tail -80
echo TAIL; tail -100 /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log 2>/dev/null
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-8000:])
finally:r.close()

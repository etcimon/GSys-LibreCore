import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''for t in hyp8-bootwitness-1cpu hyp8-bootwitness-miswrap-1cpu hyp8-bootwitness-squashfix3-1cpu hyp8-bootwitness-squashfix4-1cpu; do
 echo ===$t
 cat /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -45
 echo --witness
 cat /opt/testharness/runs/$t/output/witness.json 2>/dev/null
done'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()

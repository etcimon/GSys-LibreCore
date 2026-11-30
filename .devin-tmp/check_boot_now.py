import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''for d in hyp8-bootwitness-iqkill-canonical400 hyp8-bootwitness-iqkill-fastsmall hyp8-bootwitness-iqkill-fasttime hyp8-bootwitness-iqkill-smallnorand hyp8-bootwitness-iqkill-smalltrace; do echo ===$d; grep cycprog /opt/testharness/runs/$d/output/run-hyp8.log 2>/dev/null | tail -1; tail -1 /opt/testharness/runs/$d/output/uart.log 2>/dev/null; done; echo ===watch2; tail -30 /opt/testharness/runs/bootwatch2-iqkill-openwrt.log 2>/dev/null'''
p=r.run(cmd,check=False,capture=True,timeout=25);print(p.stdout);print(p.stderr[-200:])
r.close()

import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''for d in hyp8-bootwitness-iqkill-smalltrace hyp8-bootwitness-iqkill-canonical400 hyp8-bootwitness-iqkill-fastsmall hyp8-bootwitness-iqkill-fasttrust hyp8-bootwitness-iqkill-fasttrustsmall; do echo ===$d; grep cycprog /opt/testharness/runs/$d/output/run-hyp8.log 2>/dev/null | tail -1; ls -l /opt/testharness/runs/$d/output 2>/dev/null | grep -E "fault_window|trace|run-hyp8" | head -3; done; echo ===watch; tail -20 /opt/testharness/runs/bootwatch2-iqkill-openwrt.log 2>/dev/null'''
p=r.run(cmd,check=False,capture=True,timeout=30);print(p.stdout);print(p.stderr[-200:])
r.close()

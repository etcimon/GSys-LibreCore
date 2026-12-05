import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo INVAL; grep -aE 'SUCCESS|FAIL|tohost|mc_verdict|mc_gap|backpressured|mc_inval' /opt/testharness/runs/mc-squashfix3-directed-t1/output/mc_inval_bp_stress.log 2>/dev/null | tail -30; echo BRANCHY; grep -aE 'SUCCESS|FAIL|tohost|mc_verdict|mc_gap' /opt/testharness/runs/mc-squashfix3-directed-t1/output/mc_branchy.log 2>/dev/null | tail -20; echo REDIRECT; grep -aE 'SUCCESS|FAIL|tohost|mc_verdict' /opt/testharness/runs/mc-squashfix3-directed-t1/output/mini_fetch_redirect_chain.log 2>/dev/null | tail -12"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()

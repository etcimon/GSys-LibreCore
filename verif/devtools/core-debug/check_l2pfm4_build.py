import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="echo BIN; ls -l /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model/Variane_testharness 2>/dev/null || echo no; echo OBJS; find /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model -name '*.o' 2>/dev/null | wc -l; echo LOGTAIL; tail -8 /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model/build.log 2>/dev/null; echo ERR; grep -iE 'error:|Error [0-9]|undefined reference' /opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model/build.log 2>/dev/null | tail -5"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()

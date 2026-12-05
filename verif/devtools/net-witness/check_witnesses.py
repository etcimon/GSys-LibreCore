import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
integs=['hyp8-witness-l3d8q0xpgqr-fsarb','hyp8-witness-hitmax-l2pfevict-l3d8q0','hyp8-witness-l3pf4xpgqr-l2pfevict','hyp8-witness-l3pf4xpgqr-l2es']
lines=[]
for integ in integs:
 lines.append(f"if test -x /opt/testharness/runs/{integ}/output/model/Variane_testharness; then echo {integ}:READY; else echo {integ}:BUILDING; fi")
cmd='; '.join(lines)+"; echo PROCS; ps -eo pid,stat,etimes,pcpu,cmd | grep -E 'verilator_bin|g6lc_mc_build|launch.sh' | grep -v grep | head -20 || true"
r=th.Remote(th.HOST)
try:
 r.start_master();p=r.run(cmd,check=False,capture=True,timeout=15);print(p.stdout)
finally:r.close()

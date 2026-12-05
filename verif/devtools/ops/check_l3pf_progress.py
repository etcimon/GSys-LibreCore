import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo '---size'; ls -lh /opt/testharness/runs/hyp8-witness-l3pf-r704fix/output/run-hyp8.log 2>/dev/null; echo '---progress'; grep -E '\[mc_cache\]|\[mc_hub\]|stall-census|cycprog|OpenSBI|Linux version|SUCCESS|FAILED|panic|Oops' /opt/testharness/runs/hyp8-witness-l3pf-r704fix/output/run-hyp8.log 2>/dev/null | tail -50; echo '---errors'; grep -E '%Error|Assertion|HANG|hang' /opt/testharness/runs/hyp8-witness-l3pf-r704fix/output/run-hyp8.log 2>/dev/null | tail -25; echo '---procs'; ps -eo pid,etime,pcpu,args | grep -E 'hyp8-witness-l3pf|Variane_testharness' | grep -v grep | head -6"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()

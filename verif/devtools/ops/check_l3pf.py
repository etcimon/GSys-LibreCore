import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""echo '---procs'; ps -eo pid,ppid,etime,pcpu,pmem,args | grep -E 'hyp8-witness-l3pf|closure-mc-l3pf|Variane_testharness' | grep -v grep | head -20; echo '---driver'; tail -25 /opt/testharness/runs/hyp8-witness-l3pf-r704fix/output/build_driver.log 2>/dev/null || echo no_driver; echo '---run'; tail -15 /opt/testharness/runs/hyp8-witness-l3pf-r704fix/output/run-hyp8.log 2>/dev/null || echo no_runlog"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
print('RC',p.returncode)
r.close()

import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""ps -o pid,ppid,etime,stat,pcpu,cmd -p 1574881 2>/dev/null; pgrep -af 'hyp8-witness-l3pf4xpg|closure-mc-l3pf4xpg' | head -10; ls -l /opt/testharness/runs/hyp8-witness-l3pf4xpg/output/build_driver.log 2>/dev/null; tail -5 /opt/testharness/runs/hyp8-witness-l3pf4xpg/output/build_driver.log 2>/dev/null"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()

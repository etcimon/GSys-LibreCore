import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# These witnesses are obsolete now that symbols identify the pre-time_init SLUB random phase.
# Keep canonical400, fastsmall, and smallnorand running.
cmd='''for p in 3281774 3258907 3259500; do if kill -0 $p 2>/dev/null; then kill $p 2>/dev/null && echo stopped:$p || echo killfailed:$p; else echo absent:$p; fi; done; sleep 1; ps -eo pid,pcpu,etime,cmd | grep Variane_testharness | grep -v grep'''
p=r.run(cmd,check=False,capture=True,timeout=20);print(p.stdout);print(p.stderr[-200:])
r.close()

import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="date; stat -c 'mtime=%y size=%s' /opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l2_write_read.log 2>/dev/null; echo PROC; ps -eo pid,etime,pcpu,time,args | grep -E 'mc_l2_write_read|mc-directed-l3pf4xpgqr|V[g]6lc' | grep -v grep | tail -15; echo LOAD; uptime; echo COMPILE; ps -eo pid,pcpu,time,args | grep -E 'ccache|g\+\+|clang\+\+' | grep -v grep | head -5"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()

import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""for p in 1523829 1561250; do echo PID$p; ps -o pid,ppid,etime,stat,pcpu,pmem,cmd --forest -g $(ps -o sid= -p $p 2>/dev/null | tr -d ' ') 2>/dev/null | head -30; echo CHILDREN; pgrep -P $p -a; done"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()

import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo PROCS
ps -eo pid,etime,pcpu,pmem,rss,args | grep -E 'hyp8-witness-l3pf4|closure-mc-l3pf4' | grep -v grep | head -8
echo BUILDMTIME
stat -c '%y %s' /opt/testharness/runs/hyp8-witness-l3pf4/output/model/build.log 2>/dev/null
echo OBJS
find /opt/testharness/runs/hyp8-witness-l3pf4/output/model -maxdepth 1 -name '*.o' 2>/dev/null | wc -l
echo TAIL
tail -8 /opt/testharness/runs/hyp8-witness-l3pf4/output/model/build.log 2>/dev/null"""
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout[-4500:])
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()

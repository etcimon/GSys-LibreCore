import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""python3 - <<'Q'
import glob,os
for t in ['hyp8-witness-l3pf-wfifo','hyp8-witness-l3pf2']:
 d=f'/opt/testharness/runs/{t}/output/model'
 objs=glob.glob(d+'/*.o')
 cpp=glob.glob(d+'/*.cpp')
 print(t,'binary',os.path.exists(d+'/Variane_testharness'),'objs',len(objs),'cpp',len(cpp))
 print(' newest',sorted([(os.path.getmtime(x),os.path.basename(x)) for x in objs])[-1][1] if objs else '-')
Q"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()

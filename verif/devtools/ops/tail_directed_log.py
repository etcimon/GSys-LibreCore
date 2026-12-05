import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]; TEST=sys.argv[2]
r=th.Remote(th.HOST); r.start_master()
cmd=f"tail -35 /opt/testharness/runs/{TAG}/output/{TEST}.log 2>/dev/null"
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout[-4500:])
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()

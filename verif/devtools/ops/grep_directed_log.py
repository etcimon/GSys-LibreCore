import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'mc-directed-wfifo-t1'
TEST=sys.argv[2] if len(sys.argv)>2 else 'mc_l2_write_read'
r=th.Remote(th.HOST); r.start_master()
cmd=f"""grep -E 'cycprog|mc_verdict|mc_cache|simulation' /opt/testharness/runs/{TAG}/output/{TEST}.log 2>/dev/null | tail -12
echo SIZE
stat -c %s /opt/testharness/runs/{TAG}/output/{TEST}.log 2>/dev/null"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout[-2500:])
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()

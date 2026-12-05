import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]; TEST=sys.argv[2]
r=th.Remote(th.HOST); r.start_master()
cmd=f"grep -aE 'SUCCESS|FAILED|mc_cache|mc_verdict|CPU time|Wall clock' /opt/testharness/runs/{TAG}/output/{TEST}.log 2>/dev/null | tail -25"
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout[-3500:])
r.close()

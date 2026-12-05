import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="grep -n -A28 -B4 'mc_cache' /opt/testharness/tracedb/ingest.py | head -120"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()

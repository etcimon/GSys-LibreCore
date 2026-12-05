import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 for tag in ['hyp8-bootwitness-sfencefix-freezetrace','hyp8-bootwitness-sfencefix-long1']:
  q=r.run(f"echo 'SELECT status,started_at,ended_at FROM runs WHERE tag=\"{tag}\" ORDER BY id DESC LIMIT 1;' | sqlite3 /opt/testharness/tracedb/hyp8-trace.sqlite",check=False,capture=True)
  print(tag,'db',q.stdout.strip())
  t=r.run(f"tail -80 /opt/testharness/runs/{tag}/output/run-hyp8.log 2>/dev/null | tr '\r' '\n' | grep -E '\[cycprog\]|ERROR|FAILED|Assertion|hang\]' | tail -12",check=False,capture=True)
  print(t.stdout[-2000:])
finally:r.close()

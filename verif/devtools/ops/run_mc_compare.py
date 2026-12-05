import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
r.push(Path('.devin-tmp/query_mc_compare_remote.py'),'/tmp/query_mc_compare_remote.py')
cmd='python3 /tmp/query_mc_compare_remote.py '+' '.join(sys.argv[1:])
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
if p.stderr: print('ERR',p.stderr[:500])
r.close()

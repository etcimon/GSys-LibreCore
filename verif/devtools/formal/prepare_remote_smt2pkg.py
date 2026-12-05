import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
r.push_tree(Path('.'),Path('.devin-tmp/smt2pkg-files.txt'),'/opt/testharness/smt2pkg')
cmd='''set -e
mkdir -p /opt/testharness/smt2pkg/out
cd /opt/testharness/smt2pkg
G6LC_SMT2=/opt/testharness/smt2pkg/software/smt2-linux SMT2_LINUX_OUT=/opt/testharness/smt2pkg/out bash software/smt2-linux/scripts/fetch-opensbi.sh
'''
p=r.run(cmd,check=False,capture=True,timeout=120)
print('OUT',p.stdout[-1000:]);print('ERR',p.stderr[-500:])
r.close()

import sys
from pathlib import Path
sys.path.insert(0, str(Path('verif/regress/remote').resolve()))
import testharness_proxy as th
# usage: th_push_exec.py local remote_path timeout command...
local=Path(sys.argv[1]); rp=sys.argv[2]; timeout=float(sys.argv[3]); cmd=' '.join(sys.argv[4:]) or f'bash {rp}'
rem=th.Remote(th.HOST)
try:
 rem.start_master(); rem.push(local,rp)
 proc=rem.run(cmd,check=False,capture=True,timeout=timeout)
 sys.stdout.write(proc.stdout or '')
 if proc.stderr: sys.stderr.write(proc.stderr)
 sys.exit(proc.returncode)
finally: rem.close()

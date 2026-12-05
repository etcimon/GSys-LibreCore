import sys
from pathlib import Path
sys.path.insert(0, str(Path('verif/regress/remote').resolve()))
import testharness_proxy as th
if len(sys.argv)<4:
 print('usage: th_push_run.py local remote_path timeout [pullremote localdir]')
 sys.exit(2)
local=Path(sys.argv[1]); rp=sys.argv[2]; timeout=float(sys.argv[3])
rem=th.Remote(th.HOST)
try:
 rem.start_master()
 rem.push(local,rp)
 proc=rem.run(f'bash {rp}',check=False,capture=True,timeout=timeout)
 sys.stdout.write(proc.stdout or '')
 if proc.stderr: sys.stderr.write(proc.stderr)
 rc=proc.returncode
 if len(sys.argv)>=6:
  dest=Path(sys.argv[5]); dest.mkdir(parents=True,exist_ok=True)
  rem.pull(sys.argv[4],dest,optional=True)
 sys.exit(rc)
finally:
 rem.close()

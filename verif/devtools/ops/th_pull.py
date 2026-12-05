import sys
from pathlib import Path
sys.path.insert(0, str(Path('verif/regress/remote').resolve()))
import testharness_proxy as th
rem=th.Remote(th.HOST)
try:
 rem.start_master()
 dest=Path(sys.argv[2]); dest.mkdir(parents=True,exist_ok=True)
 rem.pull(sys.argv[1],dest,optional=True)
finally:
 rem.close()

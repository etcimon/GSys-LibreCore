import sys
from pathlib import Path
sys.path.insert(0, str(Path('verif/regress/remote').resolve()))
import testharness_proxy as th
script = Path(sys.argv[1]).read_text(encoding='utf-8')
rem = th.Remote(th.HOST)
try:
    rem.start_master()
    proc = rem.run('cd /opt/testharness && ' + script, check=False, capture=True, timeout=float(sys.argv[2]) if len(sys.argv)>2 else 60)
    sys.stdout.write(proc.stdout or '')
    if proc.stderr:
        sys.stderr.write(proc.stderr)
    sys.exit(proc.returncode)
finally:
    rem.close()

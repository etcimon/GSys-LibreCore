import sys
from pathlib import Path
ROOT = Path("/mnt/e/cva6")
sys.path.insert(0, str(ROOT / "verif" / "regress" / "remote"))
from testharness_proxy import HOST, Remote

r = Remote(HOST, verbose=False)
try:
    script = sys.argv[1] if len(sys.argv) > 1 else ""
    out = r.run(script, check=False)
    print(out)
finally:
    r.close()

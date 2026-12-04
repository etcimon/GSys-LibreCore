#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Push bootwatch.py plus a config to the testharness host and start the
# requested mode detached. Idempotent per mode+log: refuses duplicates.
#
#   CONFIG=path/to/specs.json MODE=watch|autostop|ingest bash run_bootwatch.sh
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONFIG=${CONFIG:?set CONFIG to the bootwatch JSON config}
MODE=${MODE:-watch}
HOST=${TH_REMOTE_HOST:-ovh_calltorch}
ROOT=$(cd "$HERE/../../../.." && pwd)

python3 - "$HERE" "$CONFIG" "$MODE" "$HOST" "$ROOT" <<'PYEOF'
import base64, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[5]) / 'verif/regress/remote'))
import testharness_proxy as th
here, config, mode, host = sys.argv[1], sys.argv[2], sys.argv[3]
bw = Path(here, 'bootwatch.py').read_bytes()
cfg = Path(config).read_bytes()
r = th.Remote(host); r.start_master()
for name, data in [('bootwatch.py', bw), ('bootwatch-config.json', cfg)]:
    enc = base64.b64encode(data).decode()
    r.run(f'echo {enc} | base64 -d > /opt/testharness/runs/{name}', check=True, capture=True, timeout=20)
alive = r.run("pgrep -f 'bootwatch.py.*" + mode + "' || true", capture=True, check=False, timeout=10).stdout.strip()
if alive:
    print(f'bootwatch {mode} already running pid={alive}; not duplicating')
else:
    r.run('nohup python3 /opt/testharness/runs/bootwatch.py --config /opt/testharness/runs/bootwatch-config.json '
          + mode + ' >> /opt/testharness/runs/bootwatch-' + mode + '.nohup 2>&1 < /dev/null & echo started-$!',
          check=True, capture=True, timeout=10)
    print(f'bootwatch {mode} started on {host}')
r.close()
PYEOF

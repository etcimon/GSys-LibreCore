#!/usr/bin/env python3
"""Push updated ingest.py & query.py to remote and re-run analyze_events in-place."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'verif/regress/remote'))
import testharness_proxy as th

rem = th.Remote(th.HOST)
try:
    rem.start_master()
    rem.push(ROOT / 'verif/regress/remote/hyp8/tracedb/ingest.py', '/opt/testharness/tracedb/ingest.py')
    rem.push(ROOT / 'verif/regress/remote/hyp8/tracedb/query.py', '/opt/testharness/tracedb/query.py')
    cmd = (
        "python3 -c \"import sqlite3, sys; sys.path.insert(0, '/opt/testharness/tracedb'); "
        "import ingest; db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite'); "
        "ingest.analyze_events(db, only_missing=False); db.commit(); db.close(); print('REANALYZE_OK')\" && "
        "python3 /opt/testharness/tracedb/query.py --db /opt/testharness/tracedb/hyp8-trace.sqlite buckets && "
        "echo '--- PRIMARY ---' && "
        "python3 /opt/testharness/tracedb/query.py --db /opt/testharness/tracedb/hyp8-trace.sqlite primary"
    )
    p = rem.run(cmd, check=False, capture=True, timeout=120)
    print(p.stdout)
    if p.stderr:
        print(p.stderr, file=sys.stderr)
    raise SystemExit(p.returncode)
finally:
    rem.close()

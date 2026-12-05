#!/usr/bin/env python3
"""Quoting-free remote tracedb helper using testharness_proxy Remote.push/run."""
import argparse
import shlex
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'verif/regress/remote'))
import testharness_proxy as th

REMOTE_DB = '/opt/testharness/tracedb/hyp8-trace.sqlite'
REMOTE_QUERY = '/opt/testharness/tracedb/query.py'
LOCAL_QUERY = Path(__file__).resolve().parents[1] / 'verif/regress/remote/hyp8/tracedb/query.py'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--deploy-query', action='store_true',
                    help='push local tracedb/query.py to remote /opt/testharness/tracedb/query.py')
    ap.add_argument('--sql-file', help='push local SQL file and execute via query.py sql -f')
    ap.add_argument('--report', nargs='+', help='run query.py report args, e.g. --report primary')
    ap.add_argument('--db', default=REMOTE_DB)
    ap.add_argument('--timeout', type=float, default=120.0)
    a = ap.parse_args()

    rem = th.Remote(th.HOST)
    try:
        rem.start_master()
        if a.deploy_query:
            rem.push(LOCAL_QUERY, REMOTE_QUERY)
        if a.sql_file:
            p = Path(a.sql_file).resolve()
            rem.push(p, '/tmp/hyp8_query.sql')
            cmd = f'python3 {shlex.quote(REMOTE_QUERY)} --db {shlex.quote(a.db)} sql -f /tmp/hyp8_query.sql'
            res = rem.run(cmd, check=False, capture=True, timeout=a.timeout)
            sys.stdout.write(res.stdout)
            if res.stderr:
                sys.stderr.write(res.stderr)
            return res.returncode
        if a.report:
            args = ' '.join(shlex.quote(x) for x in a.report)
            cmd = f'python3 {shlex.quote(REMOTE_QUERY)} --db {shlex.quote(a.db)} {args}'
            res = rem.run(cmd, check=False, capture=True, timeout=a.timeout)
            sys.stdout.write(res.stdout)
            if res.stderr:
                sys.stderr.write(res.stderr)
            return res.returncode
        return 0
    finally:
        rem.close()


if __name__ == '__main__':
    raise SystemExit(main())

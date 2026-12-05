#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Witness-campaign testdb ingest with correct UART reconstruction.

Runs ON the harness (/tmp/ingest_witness_db.py there) against
/opt/testharness/runs/*/output/run-hyp8.log and maintains
/tmp/witness_db.sqlite. Verdict semantics: genuine success requires a
nonzero-tohost exit; every '(tohost = 0) after N cycles' SUCCESS line is a
harness budget-timeout artifact, never a pass. UART text MUST be
reconstructed from [uart] per-char records before marker extraction - the
raw log never contains contiguous NETWIT/NETPROBE substrings.
"""
import sqlite3, re
from pathlib import Path

db = sqlite3.connect('/tmp/witness_db.sqlite')
c = db.cursor()
c.execute('''CREATE TABLE IF NOT EXISTS runs(
 tag TEXT PRIMARY KEY, success INT, netprobe INT, netwit INT,
 last_cyc INT, retired INT, uart_len INT, nw_markers INT, last_marker TEXT,
 panic INT, init_killed INT, userspace INT, timeout_artifact INT)''')
n = 0
for rundir in sorted(Path('/opt/testharness/runs').iterdir()):
    tag = rundir.name
    if not tag.startswith(('hyp8-net', 'hyp8-openwrt', 'hyp8-tohtest', 'fw1cpu-net', 'hyp8-crashrepro')):
        continue
    p = rundir / 'output/run-hyp8.log'
    if not p.exists():
        continue
    try:
        d = p.read_bytes()
    except OSError:
        continue
    cycs = re.findall(rb'cyc=(\d+)', d)
    last = int(cycs[-1]) if cycs else 0
    ret = re.findall(rb'retired=(\d+)', d)
    retired = int(ret[-1]) if ret else 0
    t = b''.join(re.findall(rb'\[uart\] (.)', d, re.S)).decode('utf8', 'replace')
    nwl = [l.strip()[:80] for l in t.splitlines() if ('NETWIT' in l or 'NETPROBE' in l or 'CRASHTEST' in l)]
    nw = sum(1 for l in nwl if 'NETWIT' in l)
    npr = sum(1 for l in nwl if 'NETPROBE' in l)
    timeout = 1 if b'(tohost = 0) after' in d else 0
    suc = 1 if (b'*** SUCCESS ***' in d and not timeout) else 0
    panic = 1 if 'Kernel panic' in t else 0
    initk = 1 if 'Attempted to kill init' in t else 0
    usp = 1 if ('NETWIT_INIT_START' in t or 'Run /init as init process' in t
                or 'NETPROBE_STATIC_NET_INIT' in t or 'NETPROBE_INIT' in t
                or 'CRASHTEST_INIT_START' in t) else 0
    lm = nwl[-1][:80] if nwl else ''
    row = (tag, suc, 1 if npr else 0, 1 if nw else 0, last, retired, len(t),
           len(nwl), lm, panic, initk, usp, timeout)
    c.execute('INSERT OR REPLACE INTO runs VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)', row)
    n += 1
db.commit()
print('ingested', n)

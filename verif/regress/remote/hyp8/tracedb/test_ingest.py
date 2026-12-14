# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Regression witnesses for multi-core hang attribution and recovery."""
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

import ingest
import query


class HangEvidence(unittest.TestCase):
    def setUp(self):
        self.q = query.Q(':memory:')
        self.db = self.q.db
        self.addCleanup(self.db.close)
        self.db.executescript(ingest.SCHEMA)

    def test_only_head_owner_can_resolve(self):
        lines = [
            '[hang] cyc=100 since_ack=3000 sb_empty=0 halt=0 at=top.gen_core[1]',
            '[hang] SB head slot=4 issued=1 fu=1 op=39 pc=80000004',
            '[hang] SBX slot=4 hart=1',
            '[hang] SBX slot=5 hart=0',
            '[hang] FE: | halt=1',
        ]
        for cycle in (200, 400):
            for core in (0, 1):
                for hart in (0, 1):
                    ret = 10 if (core, hart) == (1, 1) else cycle
                    lines.append(f'[stall-census] periodic cyc={cycle} hart={hart} '
                                 f'ret={ret} at=top.gen_core[{core}]')
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run.log'
            log.write_text('\n'.join(lines) + '\n')
            ingest.ingest_run(self.db, 'mc', 'boot', 'witness', log, Path(d), {},
                              SimpleNamespace(force=False, window=0))
        self.assertEqual(self.db.execute('SELECT cores,harts FROM run').fetchone(), (2, 2))
        core, hart, detail = self.db.execute('SELECT core,hart,detail FROM event').fetchone()
        self.assertEqual((core, hart, json.loads(detail)['top']['halt']), (1, 1, '0'))
        report = self.q.threads(SimpleNamespace(run=['mc']))
        self.assertEqual([line.split()[-1] for line in report.splitlines()[2:]], ['0', '0', '0', '1'])
        evidence = 'SELECT evidence FROM event_analysis'
        self.assertEqual(self.db.execute(evidence).fetchone(), ('hang-unresolved',))
        self.db.execute("UPDATE census SET ret=11 WHERE kind='periodic.core1' AND hart=1 AND cycle=400")
        ingest.analyze_run_events(self.db, 1)
        self.assertEqual(self.db.execute(evidence).fetchone(), ('hang-resolved',))
        self.db.execute('UPDATE event SET hart=NULL')
        ingest.analyze_run_events(self.db, 1)
        self.assertEqual(self.db.execute(evidence).fetchone(), ('hang-unresolved',))

    def test_legacy_unscoped_single_core(self):
        self.db.execute('INSERT INTO run(id,cores,harts) VALUES(1,1,1)')
        self.db.execute("INSERT INTO event(run_id,cycle,class,etype,aux) "
                        "VALUES(1,100,'hang','hang.fu1.op39','since_ack=3000')")
        self.db.executemany("INSERT INTO census(run_id,cycle,kind,hart,ret) VALUES(1,?,?,0,?)",
                            [(200, 'periodic', 1), (400, 'periodic', 2), (401, 'final', 2)])
        ingest.analyze_run_events(self.db, 1)
        self.assertEqual(self.db.execute('SELECT evidence FROM event_analysis').fetchone(),
                         ('hang-resolved',))

    def test_retirecheck_requires_exact_local_cycle_and_core(self):
        self.db.execute("INSERT INTO run(id,tag,kind) VALUES(1,'mc','witness')")
        self.db.executemany('INSERT INTO thread(run_id,core,hart) VALUES(1,?,0)', [(0,), (1,)])
        self.db.executemany('INSERT INTO census(run_id,cycle,kind,hart,ret) VALUES(1,?,?,0,?)',
                            [(200, 'periodic.core0', 7), (200, 'periodic.core1', 12),
                             (201, 'final.core0', 9)])
        self.db.executemany("INSERT INTO event(run_id,cycle,core,hart,class,etype,detail) "
                            "VALUES(1,?,?,0,'progress','progress.cycprog',?)",
                            [(200, 0, '{"retired":9}'), (201, 1, '{"retired":12}')])
        report = self.q.retirecheck(SimpleNamespace(run=['mc'])).splitlines()
        self.assertEqual(report[2].split(), ['mc', '0', '0', '1', '1', '200', '2', '2'])
        self.assertEqual(report[3].split(), ['mc', '1', '0', '0'])

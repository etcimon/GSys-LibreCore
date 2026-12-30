# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Regression witnesses for multi-core hang attribution and recovery."""
import hashlib
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import ingest
import query


class HangEvidence(unittest.TestCase):
    def setUp(self):
        self.q = query.Q(':memory:')
        self.db = self.q.db
        self.addCleanup(self.db.close)
        self.db.executescript(ingest.SCHEMA)

    def test_prf_read_before_write_is_evidence_not_a_retired_fault(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run.log'
            hit = '[PRF_RAW] cyc=1515819 port=0 pc=0x80f11740 tid=1 op=5 fu=3 src=rs2 prs=7'
            log.write_text(hit + '\n' + hit + ' at=top.gen_core[2].i_dispatch\n'
                           '[PRF_RAW] cyc=1400 port=0 pc=0x80\n')
            ingest.ingest_run(self.db, 'early', 'boot', 'witness', log, log.parent, {},
                              SimpleNamespace(force=False, window=0))
            rows = self.db.execute("SELECT cycle,pc,core,bucket FROM v_event_ex WHERE etype='prf.raw' "
                                   "ORDER BY seq").fetchall()
            self.assertEqual(rows, [(1515819, '0000000080f11740', c, 'primary-candidate')
                                    for c in (None, 2)])
            self.assertEqual(self.db.execute('SELECT verdict FROM run').fetchone(), ('running',))

    def test_idle_console_escape_does_not_backdate_kernel_panic(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run.log'
            log.write_bytes(b'[cycprog] cyc=101500000 hart=0 retired=1 last_pc=80000000\n'
                            b'[uart] \x1b\n[uart] \x1b\n'
                            b'[cycprog] cyc=328000000 hart=0 retired=2 last_pc=80000004\n'
                            + b''.join(b'[uart] ' + bytes([ch]) + b'\n'
                                       for ch in b'[    6.329901] Kernel panic\n'))
            run = ingest.Run('linux', 'boot', 'witness', log, {})
            ingest.parse_log(run)
            self.assertEqual(run.uart, [(1, 328000000, 6.329901, '[    6.329901] Kernel panic')])

    def test_early_boot_panic_not_hidden_by_same_second_uart_sampling(self):
        self.db.execute("INSERT INTO run(id,tag,test,verdict) VALUES(1,'early','boot','kernel-error')")
        self.db.executemany('INSERT INTO uart VALUES(1,?,NULL,0.0,?)', [
            (1, 'bootconsole'), (2, 'WARNING: CPU: 0 PID: 0 at pcpu_alloc'),
            (3, 'Kernel panic - not syncing: Fatal exception in interrupt')])
        args = SimpleNamespace(run=['early'], n=0)
        for report in (self.q.uart(args), self.q.panics(args)):
            self.assertIn('pcpu_alloc', report)
            self.assertIn('Fatal exception in interrupt', report)

    def test_alias_does_not_double_count_stale_witness(self):
        self.db.executemany("INSERT INTO run(id,tag,test,log_path,log_mtime,verdict) "
                            "VALUES(?,?,'boot','/runs/mc/output/run-hyp8.log',?,?)",
                            [(1, '/runs/mc', 10, 'running'), (2, 'mc', 20, 'no-shell')])
        self.assertEqual(self.q.run_ids([]), [2])
        self.assertEqual(self.q.run_ids(['m']), [2])
        self.assertNotIn('running', self.q.runs(SimpleNamespace()))
        self.assertEqual(self.q.run_ids(['/runs/mc']), [1])

    def test_unchanged_log_rechecks_late_uart_and_receipt(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            log = out / 'run.log'
            log.write_bytes(b'[snapshot] restored cycle=100\n'
                            b'[probe] [uart] o[uart] k\n[uart] \n[uart] uart_bytes=2\n')
            uart = out / 'uart.txt'
            meta = {'snap_state': 'restored', 'snap_cycle': 100}

            def verdict():
                ingest.ingest_run(self.db, 'mc', 'resume', 'snapshot', log, out, meta,
                                  SimpleNamespace(force=False, window=0))
                return self.db.execute('SELECT verdict FROM run').fetchone()[0]

            with patch.object(Path, 'read_bytes', side_effect=AssertionError('whole log read')):
                verdict()
            self.assertEqual(self.db.execute('SELECT text FROM uart').fetchall(), [('ok',)])
            uart.write_text('RESVAL_BEGIN 1 cpus=8\nRESVAL_END pass=4 fail=0\n')
            self.assertNotEqual(verdict(), 'pass')
            with uart.open('a') as f:
                f.write('RESVAL_RUN_RC=0\n')
            self.assertEqual(verdict(), 'pass')
            meta['snap_state'] = 'error'
            self.assertNotEqual(verdict(), 'pass')
            with uart.open('a') as f:
                f.write('RESVAL_SYS_CPU FAIL offline\n')
            self.assertEqual(verdict(), 'fail(resume-bun)')
            with uart.open('a') as f:
                f.write('Kernel panic - not syncing: Attempted to kill init!\n')
            self.assertEqual(verdict(), 'kernel-error')

    def test_quiet_witness_expires_without_log_growth(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            log = out / 'run-hyp8.log'
            log.write_text('starting\n')
            for age, expected in [(1, 'running'), (ingest.LIVE_LOG_FRESH_S + 1, 'no-shell')]:
                with patch.object(ingest.time, 'time', return_value=log.stat().st_mtime + age):
                    ingest.ingest_run(self.db, 'mc', 'boot', 'witness', log, out, {},
                                      SimpleNamespace(force=False, window=0))
                self.assertEqual(self.db.execute('SELECT verdict FROM run').fetchall(), [(expected,)])

    def test_held_export_requires_matching_sealed_media(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / 'export'
            out.mkdir()
            (out / 'run.log').write_text('*** FAILED *** (tohost = 125) after 5000 cycles\n'
                                         '*** [mc_verdict] HELD: still clock-held (exit code 125)\n'
                                         '*** [mc_verdict] program exit code 0\n')
            state = dict(state='exported', generation=1, source_snapshot='saved', source_cycle=20,
                         model_sha256='ab' * 32, firmware_sha256='cd' * 32)
            (out / 'state.json').write_text(json.dumps(state))
            image = b'0000000000000001\n'
            receipt = dict(state, format='g6lc-storamic-flash-hex64-v1', flash=8,
                           sha256=hashlib.sha256(image).hexdigest())
            (out / 'media.json').write_text(json.dumps(receipt))
            for data, expected in [(image, 'exported'), (b'f' * 16 + b'\n', 'fail(tohost=125)')]:
                (out / 'media.hex').write_bytes(data)
                _, [(test, kind, log, meta)] = ingest.discover(out.parent, out.name)
                ingest.ingest_run(self.db, out.name, test, kind, log, out, meta,
                                  SimpleNamespace(force=False, window=0))
                self.assertEqual(self.db.execute('SELECT verdict FROM run').fetchall(), [(expected,)])

    def test_rvfi_window_starts_at_first_header(self):
        with tempfile.TemporaryDirectory() as d:
            trace = Path(d) / 'trace_rvfi_hart_00.dasm'
            trace.write_text('core   0: 0x1000 (0x00100413) DASM(00100413) @303\n'
                             '3 0x1000 (0x00100413) x 8 0x1\n'
                             'core   1: 0x1004 (0x00000013) DASM(00000013) @303\n'
                             '3 0x1004 (0x00000013)\n')
            rows = ingest.rvfi_read(trace, 303, 303, 2, 0)
        self.assertEqual([(r[0], r[2], r[4]) for r in rows],
                         [(303, 0, '0000000000001000'), (303, 1, '0000000000001004')])

    def test_rvfi_interrupt_tail_cannot_overwrite_prior_retirement(self):
        with tempfile.TemporaryDirectory() as d:
            trace = Path(d) / 'trace_rvfi_hart_00.dasm'
            trace.write_text('preamble\n'
                             'core   0: 0x1000 (0x00100413) DASM(00100413) @303\n'
                             '3 0x1000 (0x00100413) x 8 0x1\n'
                             'core   INTERRUPT 0: 0x1004 (0x00000013) DASM(00000013) @313\n'
                             '1 0x1004 (0x00000013) x 9 0x2\n'
                             'core   1: 0x1008 (0x00000597) DASM(00000597) @323\n'
                             '3 0x1008 (0x00000597) x 11 0x1008\n')
            rows = ingest.rvfi_read(trace, 300, 325, 4, 0)
        self.assertEqual([(r[0], r[2], r[3], r[6], r[7]) for r in rows],
                         [(303, 0, 3, 8, '0000000000000001'),
                          (323, 1, 3, 11, '0000000000001008')])

    def test_rvfi_caps_near_anchor_not_start_of_window(self):
        with tempfile.TemporaryDirectory() as d:
            trace = Path(d) / 'trace_rvfi_hart_0a.dasm'
            trace.write_text(''.join(
                f'core   10: 0x{i:x} (0x00000013) DASM(00000013) @{i // 2}\n'
                f'3 0x{i:x} (0x00000013)\n' for i in range(2000)))
            self.assertEqual(ingest.rvfi_files(Path(d), 'boot'), [(10, trace)])

            def pcs(**kwargs):
                rows = ingest.rvfi_read(trace, 400, 800, 10, 5, **kwargs)
                return [int(r[4], 16) for r in rows]

            self.assertEqual(pcs(), list(range(800, 810)))
            self.assertEqual(pcs(anchor=700), list(range(1394, 1404)))
            self.assertEqual(pcs(anchor=400), list(range(800, 810)))
            self.assertEqual(pcs(anchor=800), list(range(1592, 1602)))

    def test_witness_metadata_formats(self):
        with tempfile.TemporaryDirectory() as d:
            for tag, fields, expected in [
                    ('firmware', {'maxCycles': 400000000, 'firmware': 'fw.elf'}, (400000000, 'fw.elf')),
                    ('wrapper', {'budget': '2000000', 'elf': 'probe.elf', 'maxCycles': 1,
                                 'firmware': 'other.elf'}, (2000000, 'probe.elf')),
                    ('legacy', {}, (0, None))]:
                out = Path(d) / tag / 'output'
                out.mkdir(parents=True)
                (out / 'run-hyp8.log').write_text('')
                (out / 'witness.json').write_text(json.dumps(fields))
                directory, [(test, kind, log, meta)] = ingest.discover(Path(d), tag)
                ingest.ingest_run(self.db, tag, test, kind, log, directory, meta,
                                  SimpleNamespace(force=False, window=0))
                self.assertEqual(self.db.execute('SELECT budget,elf FROM run WHERE tag=?',
                                                 (tag,)).fetchone(), expected)

    def test_timeline_exact_tag_and_core_scoped_samples(self):
        self.db.executemany('INSERT INTO run(id,tag,test,cores,last_cycle) VALUES(?,?,\'boot\',2,400)',
                            [(1, '/runs/mc'), (2, 'mc')])
        self.assertEqual(self.q.run_ids(['mc/boot']), [2])
        self.assertEqual(self.q.run_ids(['mc']), [2])
        self.assertEqual(self.q.run_ids(['m']), [1, 2])
        self.db.executemany('INSERT INTO census(run_id,cycle,kind,hart,ret,mem_viol,lu_replay) '
                            'VALUES(2,?,?,?,?,?,?)', [
                                (200, 'periodic.core1', 0, 700, 96, 80),
                                (200, 'periodic.core0', 0, 80, None, None),
                                (200, 'periodic.core0', 1, 5, 9, 4),
                                (375, 'final.core0', 0, 115, None, None),
                                (375, 'final.core0', 1, 15, 13, 5)])
        self.db.execute("INSERT INTO event(run_id,cycle,core,hart,class,etype,detail) "
                        "VALUES(2,100,0,0,'progress','progress.cycprog',?)", (json.dumps({'retired': 30}),))
        lines = self.q.timeline(SimpleNamespace(run=['mc'], bucket=100)).splitlines()[2:]
        self.assertEqual([line.split() for line in lines], [
            ['0', '1', '0..100', '0.300'],
            ['100', '100..200', '0.500', '0..200', '9', '4'],
            ['200'],
            ['300', '200..375', '0.200', '200..375', '4', '1']])

    def test_live_thread_and_interleaved_core_memory(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run-hyp8.log'
            log.write_text('[stall-census] periodic cyc=100 hart=0 ret=30 ipc=0.300 at=top.gen_core[0]\n'
                           '[stall-census] periodic cyc=100 hart=0 ret=60 ipc=0.600 at=top.gen_core[1]\n'
                           '[stall-census] periodic cyc=100 mem: mem_viol=7 at=top.gen_core[0]\n'
                           '[stall-census] periodic cyc=100 mem: mem_viol=4 lu_replay=0 at=top.gen_core[1]\n'
                           '[cycprog] scope=top.gen_core[0] cyc=200 hart=0 retired=80\n')
            ingest.ingest_run(self.db, 'live', 'boot', 'witness', log, Path(d), {},
                              SimpleNamespace(force=False, window=0))
        self.assertEqual(self.db.execute('SELECT kind,mem_viol,lu_replay FROM census ORDER BY kind').fetchall(),
                         [('periodic.core0', 7, None), ('periodic.core1', 4, 0)])
        self.assertEqual(self.db.execute('SELECT ipc FROM thread WHERE core=0').fetchone(), (0.4,))
        self.db.execute('UPDATE thread SET ipc=0.3 WHERE core=0')  # stale pre-fix database
        row = self.q.threads(SimpleNamespace(run=['live'])).splitlines()[2].split()
        self.assertEqual(row[:6], ['live', '0', '0', '80', '0.4', '200'])

    def test_replay_identity_and_uart_stats(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run-hyp8.log'
            log.write_text('[lu-replay] cyc=9 tid=83 pc=80011214 vaddr=80045dc8\n'
                           '[lu-replay] cyc=10 tid=2 pc=80011216 vaddr=0 hart=1 at=top.gen_core[2]\n'
                           '[lu-replay] cyc=11 tid=1 pc=\n'
                           '[uart] uart_bytes=2 uart_reads=0\n')
            (Path(d) / 'uart.txt').write_text('QR')
            ingest.ingest_run(self.db, 'diag', 'boot', 'witness', log, Path(d), {},
                              SimpleNamespace(force=False, window=0))
        self.assertEqual(self.db.execute('SELECT text FROM uart').fetchall(), [('QR',)])
        self.assertEqual(self.db.execute("SELECT cycle,core,hart,pc,addr,aux,bucket FROM v_event_ex "
                                         "WHERE etype='replay.lu' ORDER BY cycle").fetchall(), [
            (9, None, None, '0000000080011214', '0000000080045dc8', 'tid=83', 'context-noise'),
            (10, 2, 1, '0000000080011216', '0000000000000000', 'tid=2', 'context-noise')])

    def test_hang_requires_live_head_identity(self):
        lines = []
        for cycle, empty, halt, issued, valid, cancelled, replay, ex in [
                (10, 1, 1, 0, 0, 0, 0, 0), (20, 0, 0, 0, 0, 0, 0, 0),
                (30, 0, 0, 1, 0, 0, 0, 0), (40, 0, 0, 1, 1, 1, 0, 0),
                (50, 0, 0, 1, 1, 0, 1, 0), (60, 0, 0, 1, 1, 0, 0, 1),
                (70, 0, 0, 1, 1, 0, 0, 0)]:
            lines += [f'[hang] cyc={cycle} since_ack=4000 sb_empty={empty} halt={halt} at=top.gen_core[1]',
                      f'[hang] SB head slot=4 issued={issued} valid={valid} cancelled={cancelled} '
                      f'replay={replay} fu=6 op=27 pc=80 ex={ex} hart=1']
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'run.log'
            log.write_text('\n'.join(lines) + '\n')
            ingest.ingest_run(self.db, 'heads', 'boot', 'witness', log, Path(d), {},
                              SimpleNamespace(force=False, window=0))
        rows = self.db.execute('SELECT etype,pc,hart,detail FROM event ORDER BY cycle').fetchall()
        self.assertEqual([r[:3] for r in rows], [
            ('idle.halted', None, None), ('gap.no_head', None, None),
            *[('hang.fu6.op27', '0000000000000080', 1)] * 4,
            ('idle.wfi', '0000000000000080', 1)])
        self.assertEqual(json.loads(rows[0][3])['SB head']['pc'], '80')

    def test_local_clock_mapping_only_shifts_matching_anchor(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            log = out / 'run-hyp8.log'
            log.write_text('[lu-replay] cyc=100 tid=1 pc=8000 vaddr=80 hart=1 at=top.gen_core[2]\n'
                           '[lu-replay] cyc=100 tid=2 pc=8004 vaddr=88 at=top.gen_core[0]\n'
                           '[lu-replay] cyc=100 tid=3 pc=8008 vaddr=90\n'
                           '[cycprog] scope=top.gen_core[2] cyc=100 hart=1 retired=5 last_pc=8000\n'
                           '*** FAILED *** (tohost = 120) after 100 cycles (cycle budget)\n')
            (out / 'trace_rvfi_hart_00.dasm').write_text(''.join(
                f'core   0: 0x{n:x} (0x00000013) DASM(00000013) @{n}\n'
                f'3 0x{n:x} (0x00000013)\n' for n in (100, 106, 107, 120)))
            args = SimpleNamespace(force=False, window=4, anchors=8, profile_step=0,
                                   rvfi_offsets=dict(map(ingest.rvfi_offset, ['2:6', 'unscoped:20'])))
            ingest.ingest_run(self.db, 'diag', 'boot', 'witness', log, out, {}, args)
        rows = self.db.execute("SELECT id,cycle,core,json_extract(detail,'$.rvfi_anchor_cycle') "
                               "FROM event ORDER BY seq").fetchall()
        self.assertEqual([r[1:] for r in rows], [(100, 2, 106), (100, 0, None), (100, None, 120),
                                                (100, 2, 106), (100, None, None)])
        self.assertEqual(self.db.execute('SELECT cycle FROM rvfi WHERE anchor=? ORDER BY rowid',
                                         (rows[0][0],)).fetchall(), [(106,), (107,)])
        ctx = self.q._context(1, rows[0][0], 4)
        self.assertLess(ctx.index('000000000000006a'), ctx.index('>>> event (RVFI @106)'))
        self.assertLess(ctx.index('>>> event'), ctx.index('000000000000006b'))
        self.assertIn('unaligned', self.q._context(1, rows[1][0], 4))
        self.assertEqual(self.db.execute("SELECT json_extract(detail,'$.retired') FROM event "
                                         "WHERE class='progress'").fetchone(), (5,))

    def test_partial_head_cannot_prove_wedge(self):
        for payload in ('', 'slot=3 pc=80', 'slot=3 issued=1', 'issued=1 pc=xxxx hart=1'):
            with self.subTest(payload=payload), tempfile.TemporaryDirectory() as d:
                log = Path(d) / 'run.log'
                log.write_text('[hang] cyc=4000 since_ack=4000 sb_empty=0 halt=0 at=top.gen_core[0]\n'
                               + (f'[hang] SB head {payload}\n' if payload else '')
                               + '*** SUCCESS *** (tohost = 0) after 5000 cycles (cycle budget)\n')
                run = ingest.Run('sample', 'boot', 'witness', log, {})
                ingest.parse_log(run)
                self.assertEqual(run.verdict, 'incomplete')
                self.assertEqual((run.rows[0][6], run.rows[0][4], run.rows[0][8]),
                                 ('gap.no_head', None, None))

    def test_prebuilt_smokes_and_instrumented_training(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            out = root / 'suite/output'
            train = out / 'model/pgo-train'
            train.mkdir(parents=True)
            (out / 'smoke_branch.log').write_text('*** SUCCESS *** (tohost = 0) after 10 cycles\n')
            (out / 'smoke_branch.gcc.log').write_text('not a simulation')
            (train / 'train1.log').write_text('[2978] %Error: l2.sv:412: Assertion failed in TOP: row\n')
            (train / 'train2.log').touch()
            (train / 'training.log').write_text('not a simulation')
            (out / 'ipc_suite_results.json').write_text('{"tag":"scalar"}')
            _, runs = ingest.discover(root, 'suite')
            self.assertEqual([(test, kind, meta['intTag']) for test, kind, _, meta in runs],
                             [('smoke_branch', 'smoke', 'scalar'), ('pgo-train1', 'training', 'suite')])
            for test, kind, log, meta in runs:
                ingest.ingest_run(self.db, 'suite', test, kind, log, out, meta,
                                  SimpleNamespace(force=False, window=0))
            self.assertEqual(self.db.execute('SELECT verdict FROM run ORDER BY id').fetchall(),
                             [('pass',), ('fail(model-assert)',)])

    def test_ipc_assertion_overrides_missing_or_success_banner(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'mc_branchy.log'
            for tag, banner in [('aborted', ''), ('late', '*** SUCCESS *** (tohost = 0) after 1885 cycles\n')]:
                log.write_text(banner + '[1886] %Error: g6lc_loop_buffer.sv:480: Assertion failed in '
                               'TOP.i_lbuf: split fill compare differs from the reference\n')
                ingest.ingest_run(self.db, tag, 'mc_branchy', 'smoke', log, log.parent, {},
                                  SimpleNamespace(force=False, window=0))
                self.assertEqual(self.db.execute('SELECT verdict FROM run WHERE tag=?',
                                                 (tag,)).fetchone(), ('fail(model-assert)',))

    def test_mc_program_and_peer_verdicts(self):
        held = '*** [mc_verdict] HELD: still clock-held (exit code 125)\n'
        bad = '*** [mc_verdict] FAIL: a core ran and then stopped retiring (exit code 126)\n'
        for tag, kind, rc, peer, prog, expected in [
                ('held-probe', 'probe', 125, held, 0, 'pass'),
                ('held-training', 'training', 125, held, 0, 'trained-held'),
                ('failed-training', 'training', 125, held, 2, 'fail(tohost=125)'),
                ('held-bad', 'smoke', 125, held, 9, 'fail(progExit=9)'),
                ('no-overlay', 'probe', 125, '', 0, 'fail(tohost=125)'),
                ('held-boot', 'witness', 125, held, 0, 'fail(tohost=125)'),
                ('budget', 'witness', 120, held, 0, 'incomplete'),
                ('hung', 'witness', 126, bad, 0, 'fail(tohost=126)'),
                ('silent', 'witness', 127, '', 0, 'fail(tohost=127)'),
                ('both', 'probe', 125, held, 0, 'fail(mc-peer)')]:
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as d:
                log = Path(d) / 'run.log'
                suffix = ' (cycle budget)' if rc == 120 else ''
                log.write_text(f'*** FAILED *** (tohost = {rc}) after 5000 cycles{suffix}\n'
                               + peer + f'*** [mc_verdict] program exit code {prog}\n'
                               + (bad if tag == 'both' else ''))
                (Path(d) / 'uart.txt').write_text('G6LC_OPENWRT_READY\n')
                ingest.ingest_run(self.db, tag, 'test', kind, log, Path(d), {},
                                  SimpleNamespace(force=False, window=0))
                self.assertEqual(self.db.execute('SELECT verdict FROM run WHERE tag=?',
                                                 (tag,)).fetchone(), (expected,))
        report = self.q.runs(SimpleNamespace())
        self.assertIn('mc_peers', report)
        self.assertIn('held', next(s for s in report.splitlines() if 'held-probe' in s).split())
        self.assertIn('failed', next(s for s in report.splitlines() if 'both' in s).split())

    def test_budget_requires_wedge_evidence(self):
        for empty, issued, gap, expected in [(1, 0, 4000, 'incomplete'), (0, 0, 4000, 'incomplete'),
                                             (0, 1, 0, 'incomplete'), (0, 1, 4000, 'wedged')]:
            with self.subTest(empty=empty, issued=issued, gap=gap), tempfile.TemporaryDirectory() as d:
                log = Path(d) / 'run.log'
                log.write_text(f'[hang] cyc=4000 since_ack={gap} sb_empty={empty} halt=0 at=top.gen_core[0]\n'
                               f'[hang] SB head slot=3 issued={issued} valid=0 fu=1 op=39 pc=80000004 hart=1\n'
                               '*** FAILED *** (tohost = 120) after 5000 cycles (cycle budget)\n')
                run = ingest.Run('sample', 'boot', 'witness', log, {})
                ingest.parse_log(run)
                self.assertEqual(run.verdict, expected)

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

    def test_reports_keep_core_samples_separate(self):
        self.db.execute("INSERT INTO run(id,tag,kind) VALUES(1,'mc','witness')")
        self.db.executemany('INSERT INTO thread(run_id,core,hart) VALUES(1,?,?)',
                            [(0, None), (0, 0), (0, 1), (1, None), (1, 0)])
        self.db.executemany("INSERT INTO event(run_id,core,hart,cycle,class,etype,pc,aux) "
                            "VALUES(1,?,?,1,'hang','hang.fu1.op39','80','since_ack=3000')",
                            [(0, 0), (0, 1), (1, 0)])
        ingest.analyze_run_events(self.db, 1)
        args = SimpleNamespace(run=['mc'])
        expected = [['0', '0'], ['0', '1'], ['1', '0']]

        def owners(report):
            return [line.split()[1:3] for line in report(args).splitlines()[2:]]

        self.assertEqual(owners(self.q.hangs), expected)
        self.assertEqual(owners(self.q.retirecheck), expected)
        self.assertEqual(owners(self.q.threads).count(['0', 'core']), 1)

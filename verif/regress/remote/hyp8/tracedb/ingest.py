#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""hyp8 trace database: ingest Verilator run logs into one SQLite file.

One pass over a run's model log turns every diagnostic record into a row with
categorical columns (run, core, hart, class, error type, origin), so a boot
can be compared, bucketed and joined instead of grepped. RVFI context around
selected events and a sampled PC profile are pulled from the (possibly very
large) per-core traces by bisecting on their cycle stamps -- never by a full
scan.

Layouts understood (all read-only):
  witness   <run>/output/run-hyp8.log, uart.txt, witness.json,
            trace_rvfi_hart_NN.dasm
  smokes    <run>/output/<test>.log (+ smokes-results.json)
  probe     <run>/output/<test>.log, <test>/trace_rvfi_hart_NN.dasm

Tables (see SCHEMA): run, etype, event, census, uart, rvfi, pc_sample, kv,
thread, symbol. Addresses are 16-digit hex TEXT (they exceed SQLite's signed
64-bit integers); cycles are INTEGER.

  ingest.py --db hyp8.sqlite [--runs-root /opt/testharness/runs]
            [--window 300] [--anchors 6] [--profile-step 5000000] [--force]
            TAG [TAG ...]
Under the testharness proxy (`py`): HYP8_TRACE_RUNS (space-separated tags or
globs), HYP8_TRACEDB (persistent path; a copy lands in TH_OUT_DIR).
"""
import argparse
import glob
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from collections import deque
from itertools import islice
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS run(
  id INTEGER PRIMARY KEY, tag TEXT, test TEXT, kind TEXT, rev TEXT,
  int_tag TEXT, model_sha TEXT, elf TEXT, argv TEXT, budget INTEGER,
  log_path TEXT, log_bytes INTEGER, log_mtime REAL, last_cycle INTEGER,
  cores INTEGER, harts INTEGER, verdict TEXT, ingested_utc TEXT,
  UNIQUE(tag, test));
CREATE TABLE IF NOT EXISTS etype(
  etype TEXT PRIMARY KEY, class TEXT, origin TEXT, rfix TEXT, descr TEXT);
CREATE TABLE IF NOT EXISTS event(
  id INTEGER PRIMARY KEY, run_id INTEGER, seq INTEGER, cycle INTEGER,
  cycle_exact INTEGER, core INTEGER, hart INTEGER, class TEXT, etype TEXT,
  addr TEXT, pc TEXT, aux TEXT, detail TEXT, raw TEXT);
CREATE INDEX IF NOT EXISTS event_run_class ON event(run_id, class, cycle);
CREATE INDEX IF NOT EXISTS event_run_cycle ON event(run_id, cycle);
CREATE TABLE IF NOT EXISTS event_analysis(
  event_id INTEGER PRIMARY KEY, run_id INTEGER, since_ack INTEGER,
  series_n INTEGER, series_max_ack INTEGER, series_span INTEGER,
  bucket TEXT, evidence TEXT, note TEXT);
CREATE INDEX IF NOT EXISTS event_analysis_run ON event_analysis(run_id, bucket, evidence);
CREATE TABLE IF NOT EXISTS census(
  run_id INTEGER, cycle INTEGER, hart INTEGER, kind TEXT, ret INTEGER,
  ipc REAL, flush_cyc INTEGER, lu_replay INTEGER, mem_viol INTEGER,
  ldbuf_full INTEGER, detail TEXT);
CREATE INDEX IF NOT EXISTS census_run ON census(run_id, hart, cycle);
CREATE TABLE IF NOT EXISTS uart(
  run_id INTEGER, line_no INTEGER, cycle INTEGER, ktime REAL, text TEXT);
CREATE TABLE IF NOT EXISTS rvfi(
  run_id INTEGER, anchor INTEGER, cycle INTEGER, core INTEGER, hart INTEGER,
  priv INTEGER, pc TEXT, insn TEXT, rd INTEGER, rd_val TEXT, mem_addr TEXT,
  mem_val TEXT);
CREATE INDEX IF NOT EXISTS rvfi_anchor ON rvfi(run_id, anchor, cycle);
CREATE TABLE IF NOT EXISTS pc_sample(
  run_id INTEGER, cycle INTEGER, core INTEGER, hart INTEGER, priv INTEGER,
  pc TEXT, region TEXT);
CREATE INDEX IF NOT EXISTS pc_sample_run ON pc_sample(run_id, cycle);
CREATE TABLE IF NOT EXISTS kv(
  run_id INTEGER, section TEXT, key TEXT, value TEXT);
CREATE INDEX IF NOT EXISTS kv_run_key ON kv(run_id, section, key);
CREATE TABLE IF NOT EXISTS thread(
  run_id INTEGER, core INTEGER, hart INTEGER, retired INTEGER, ipc REAL,
  last_cycle INTEGER, max_gap INTEGER, wfi INTEGER);
CREATE TABLE IF NOT EXISTS symbol(
  image TEXT, addr INTEGER, size INTEGER, name TEXT);
CREATE INDEX IF NOT EXISTS symbol_addr ON symbol(image, addr);
CREATE VIEW IF NOT EXISTS v_event AS
  SELECT r.tag, r.test, r.rev, e.*, t.origin, t.rfix
  FROM event e JOIN run r ON r.id = e.run_id
  LEFT JOIN etype t ON t.etype = e.etype;
CREATE VIEW IF NOT EXISTS v_event_ex AS
  SELECT r.tag, r.test, r.rev, e.*, t.origin, t.rfix,
         a.since_ack, a.series_n, a.series_max_ack, a.series_span,
         a.bucket, a.evidence, a.note
  FROM event e JOIN run r ON r.id = e.run_id
  LEFT JOIN etype t ON t.etype = e.etype
  LEFT JOIN event_analysis a ON a.event_id = e.id;
"""

# SoC physical map (corev_apu/tb/g6lc_soc_pkg.sv): name, base, length
SOC_MAP = [
    ('debug', 0x0, 0x1000), ('rom', 0x10000, 0x10000),
    ('clint', 0x2000000, 0xC0000), ('plic', 0xC000000, 0x4000000),
    ('uart', 0x10000000, 0x1000), ('timer', 0x18000000, 0x1000),
    ('spi', 0x20000000, 0x800000), ('eth', 0x30000000, 0x10000),
    ('gpio', 0x40000000, 0x1000), ('storamic', 0x50000000, 0x4000),
    ('dram', 0x80000000, 0x40000000),
]

# A witness log still being written this recently belongs to a live run;
# 'no-shell' is only honest once the log has gone stale. Matches the
# autoingest cadence (300 s) with headroom for large-log parse time.
LIVE_LOG_FRESH_S = 300
# A commit-gap sample only counts as wedge evidence once the scoreboard has
# gone this many cycles without an acknowledge.
MIN_HANG_ACK_GAP = 2000

# error type -> (origin, rfix entry, description); matched by longest prefix
ETYPES = {
    'prf.raw': ('diagnostic', '', 'IRO accepted an integer operand before its physical register was written'),
    'axi.r.va-alias': ('stale-context', 'RFIX-131a-01/02',
                       'bus read of a truncated virtual address (load issued bare under MPRV)'),
    'axi.r.hole': ('wrong-path', 'RFIX-131a-01', 'bus read nothing decodes'),
    'axi.r.dev': ('wrong-path', 'RFIX-131a-01', 'bus error from a device window'),
    'axi.r.untagged': ('unknown', 'RFIX-131a-01', 'bus read error, harness without address tag'),
    'axi.b': ('unknown', '', 'bus write error'),
    'ptw.fetch.phys-alias': ('stale-context', 'RFIX-131a-02',
                             'fetch of an M-mode address walked under satp (xRET window)'),
    'ptw.data.phys-alias': ('stale-context', 'RFIX-131a-02',
                            'physical address walked under a stale MPRV context'),
    'ptw.data.null': ('wrong-path', 'RFIX-131a-03', 'wrong-path load, null/garbage base'),
    'ptw.fetch.null': ('wrong-path', 'RFIX-131a-04', 'wrong-path fetch, null target'),
    'ptw.data.user': ('architectural?', '', 'user data walk fault (demand paging or wrong path)'),
    'ptw.fetch.user': ('architectural?', '', 'user fetch walk fault (demand paging or wrong path)'),
    'ptw.data.kernel': ('unknown', '', 'kernel data walk fault'),
    'ptw.fetch.kernel': ('unknown', 'RFIX-131a-04', 'kernel fetch walk fault'),
    'ptw.data.noncanonical': ('wrong-path', 'RFIX-131a-03', 'data walk of a non-canonical address'),
    'ptw.fetch.noncanonical': ('wrong-path', 'RFIX-131a-04', 'fetch walk of a non-canonical address'),
    'ife.priv0': ('architectural?', '', 'instruction fault presented in U-mode'),
    'ife.priv1': ('wrong-path', 'RFIX-131a-04', 'instruction fault presented in S-mode'),
    'ife.priv3': ('wrong-path', 'RFIX-131a-04', 'instruction fault presented in M-mode'),
    'hang': ('liveness', 'RFIX-131a-05', 'commit gap over the +hang_dump threshold'),
    'idle.wfi': ('idle', '', 'commit gap with WFI at the head: the hart sleeps (not an error)'),
    'idle.halted': ('idle', '', 'commit gap on a halted/clock-held core with empty scoreboard (not an error)'),
    'gap.no_head': ('liveness', '', 'commit sample without a live scoreboard head; inspect frontend and wakeup'),
    'seqgap': ('liveness', '', 'fetch sequence gap over +seq_gap_limit'),
    'assert': ('model-assert', '', 'RTL assertion ($error/$fatal) stopped or flagged the model'),
    'tlb': ('trace', '', '+tlb_trace record'),
    'wbuf.drop': ('diagnostic', '', 'complete write-buffer obligation drop record; plain/truncated drops are observer artifacts'),
    'verdict': ('verdict', '', 'harness end-of-test line'),
    'stall.l2': ('liveness', '', '+smt_stats L2 FSM/MSHR state older than the stall gap, or live at final'),
    'stall.l3': ('liveness', '', '+smt_stats L3-as-L2 FSM/MSHR state older than the stall gap, or live at final'),
    'stall.coh': ('liveness', '', '+smt_stats coherence-hub AR/AW slot or invalidation live past the gap / at final'),
    'stall.xbar': ('liveness', '', 'xbar demux AR/AW offered and refused (id counter full / foreign select / slave)'),
    'stall.dcache': ('liveness', '', 'L1 D-cache read requests pending with no grant'),
    'stall.lu_pub': ('liveness', '', 'load_unit [pubc] periodic publish-gate stall census'),
    'replay.lu': ('diagnostic', '', '+lu_replay_trace load handed back for commit-time refetch'),
    'stall.lsq_rel': ('liveness', '', 'g6lc_lsq_release [relstall] periodic unresolved-store stall probe'),
    'progress.cycprog': ('progress', '', '+smt_cyc_progress per-hart retire/last-pc heartbeat'),
    'snapshot.saved': ('checkpoint', '', 'Verilator --savable live snapshot completed and sealed'),
    'snapshot.restored': ('checkpoint', '', 'Verilator --savable live snapshot restored cleanly'),
    'storamic.ckpt.state': ('checkpoint', '', 'native Storamic checkpoint controller state transition/final census'),
    'storamic.ckpt.error': ('checkpoint', '', 'native Storamic checkpoint error/locked recovery evidence'),
    'storamic.preload': ('checkpoint', '', 'testbench preload into checkpoint boot memory after boot_ready'),
    'warn': ('unknown', '', 'unclassified stamped warning'),
}

RE_STAMP = re.compile(rb'^\[(\d+)\] ')
RE_KV = re.compile(r'([A-Za-z_][A-Za-z0-9_\[\]\.\-]*)=([^\s|,()]+)')
RE_SCOPE_CORE = re.compile(r'gen_core\[(\d+)\]')
RE_KTIME = re.compile(r'^\[\s*(\d+\.\d+)\]')
RE_RVFI_HEAD = re.compile(rb'^core\s+(\d+): 0x([0-9a-f]+) \(0x([0-9a-f]+)\).*?(?:@(\d+))?\s*$')
RE_RVFI_TAIL = re.compile(rb'^(\d) 0x[0-9a-f]+ \(0x[0-9a-f]+\)(?: x\s*(\d+) 0x([0-9a-f]+))?'
                          rb'(?: mem 0x([0-9a-f]+)(?: 0x([0-9a-f]+))?)?')
RE_RVFI_CYC = re.compile(rb'@(\d+)\s*$')


def _kvi(kv, key, default=0):
    """int() a kv value that may be glued to interleaved log text
    (e.g. 'retired=11774/opt/...elf' when a SIGTERM banner lands mid-line)."""
    m = re.match(r'-?\d+', str(kv.get(key, default)))
    return int(m.group(0)) if m else default


def core_of(s):
    """Physical core of a record that carries its instance path (at=%m)."""
    m = RE_SCOPE_CORE.search(s)
    return int(m.group(1)) if m else None


def hx(v):
    # kv fields can be glued to interleaved log text ('0000000/opt/...elf');
    # keep the leading hex run rather than crash the whole ingest.
    m = re.match(r'[0-9a-fA-F]+', str(v))
    return f'{int(m.group(0), 16):016x}' if m else '0' * 16


def soc_region(a):
    if a >> 40:
        return 'va-alias'
    for name, base, ln in SOC_MAP:
        if base <= a < base + ln:
            return name
    return 'hole'


def va_class(a):
    if 0x80000000 <= a < 0xC0000000:
        return 'phys-alias'
    if a < 0x1000:
        return 'null'
    if a < (1 << 38):
        return 'user'
    if a >= 0xFFFFFFC000000000:
        return 'kernel'
    return 'noncanonical'


def pc_region(a):
    if a < 0x80000000:
        return 'rom' if 0x10000 <= a < 0x20000 else 'low'
    if a < 0x80200000:
        return 'firmware'
    if a < 0xC0000000:
        return 'payload-phys'
    if a >= 0xFFFFFFFF80000000:
        return 'kernel'
    if a >= 0xFFFFFFC000000000:
        return 'kernel-vm'
    return 'user'


def etype_of(e):
    best = None
    for k in ETYPES:
        if e.startswith(k) and (best is None or len(k) > len(best)):
            best = k
    return best


class Run:
    def __init__(self, tag, test, kind, log, meta):
        self.tag, self.test, self.kind, self.log = tag, test, kind, Path(log)
        self.meta = meta
        self.rows, self.census, self.kvs, self.uart = [], [], [], []
        self.seq = 0
        self.cycle = 0
        self.max_cycle = 0
        self.counts = {}
        self.threads = {}
        self.verdict = None
        self.prog_exit = None
        self.peer_held = False
        self.peer_failed = False

    def set_cyc(self, c):
        self.cycle = c
        if c > self.max_cycle:
            self.max_cycle = c

    def ev(self, cls, etype, exact=True, core=None, hart=None, addr=None, pc=None,
           aux=None, detail=None, raw=''):
        self.seq += 1
        self.rows.append((self.seq, self.cycle, int(exact), core, hart, cls, etype, addr, pc,
                          aux, json.dumps(detail) if detail else None, raw[:400]))


def parse_log(run):
    """Single pass over the model log."""
    hang = None       # open [hang] dump: [cycle, lines]
    ubuf = bytearray()   # UART line being assembled from "[uart] <char>" records
    ucyc = 0
    n_wb = n_boot = n_other = 0
    pending_census = []  # (census_idx, kind, cyc, hart, ret, ipc) awaiting core scope on mem: line

    def flush_pending_census(core_id=None):
        nonlocal pending_census
        for idx, knd, cyc_, hrt, ret_, ipc_ in pending_census:
            if core_id is not None:
                c = run.census[idx]
                run.census[idx] = c[:2] + (f'{knd}.core{core_id}',) + c[3:]
            t = run.threads.setdefault((core_id, hrt), {})
            t.update(retired=ret_, ipc=ipc_, last_cycle=cyc_)
        pending_census = []

    def uart_line(raw, cyc):
        t = raw.decode('utf-8', 'replace').strip()
        if t:
            m = RE_KTIME.match(t)
            run.uart.append((len(run.uart) + 1, cyc, float(m.group(1)) if m else None, t))

    def hang_close():
        nonlocal hang
        if not hang:
            return
        cyc, lines = hang
        d = {}
        slot_harts = {}
        for ln in lines:
            for part in ln.split(' | '):
                mk = RE_KV.search(part)
                label = (part[:mk.start()].strip() if mk else part.strip()) or 'top'
                fields = dict(RE_KV.findall(part))
                if label == 'SBX' and 'slot' in fields and 'hart' in fields:
                    slot_harts[fields['slot']] = fields['hart']
                d.setdefault(label, {}).update(fields)
        head = d.get('SB head', {})
        # hd_print emits one SBX per issued slot, not necessarily head first.
        hart = head.get('hart', slot_harts.get(head.get('slot')))
        lu = d.get('LU req:', {})
        # Parse the header line directly: later `| k=v` fragments (e.g. FE: | iq_rdy=0 halt=0)
        # also have an empty label and would otherwise clobber d['top']['halt'].
        top = dict(RE_KV.findall(lines[0]))
        d['top'].update(top)
        run.set_cyc(cyc)
        # hd_print also dumps stale slot payload when there is no live head.
        # issued denotes allocation; valid alone denotes completion, not ownership.
        # A truncated or interleaved dump is not positive evidence of a live head.
        no_head = (top.get('sb_empty') == '1' or head.get('issued') != '1' or
                   not re.fullmatch(r'[0-9a-fA-F]+', head.get('pc', '')))
        if no_head:
            head = {}
            hart = None
        idle_halt = top.get('halt') == '1' and top.get('sb_empty') == '1'
        idle_wfi = (head.get('fu') == '6' and head.get('op') == '27' and
                    head.get('issued') == '1' and head.get('valid') == '1' and
                    head.get('cancelled') == '0' and head.get('replay') == '0' and
                    head.get('ex') == '0')
        et = ('idle.halted' if idle_halt else
              'gap.no_head' if no_head else
              'idle.wfi' if idle_wfi else
              f"hang.fu{head.get('fu', '?')}.op{head.get('op', '?')}")
        run.ev('hang', et,
               core=core_of(lines[0]), hart=int(hart) if hart and hart.isdecimal() else None,
               pc=hx(head['pc']) if 'pc' in head else None,
               addr=hx(lu['vaddr']) if 'vaddr' in lu else None,
               aux=f"since_ack={top.get('since_ack')} lsu_ready={top.get('lsu_ready')} "
                   f"halt={top.get('halt')} lsu_cnt={d.get('LSU bypass', {}).get('cnt')}",
               detail=d, raw=lines[0])
        hang = None

    # Probes can precede or interrupt character records. Scan in the same
    # pass, before the fast paths, rather than rereading a multi-GiB log.
    uart_char = re.compile(rb'\[uart\] (?!uart_bytes=)(.)', re.S)
    with run.log.open('rb') as f:
        for line in f:
            if b'[uart] ' in line:
                for match in uart_char.finditer(line):
                    ch = match[1]
                    if ch in (b'\r', b'\n'):
                        if ubuf:
                            uart_line(bytes(ubuf), ucyc)
                            ubuf.clear()
                    elif not ubuf and ch == b'\x1b':
                        # Standalone console escapes can precede the next Linux
                        # line by hundreds of millions of cycles. Do not use
                        # their timestamp for the subsequent panic.
                        continue
                    else:
                        if not ubuf:
                            ucyc = run.cycle
                        ubuf += ch
            # fast paths: the two volume classes
            if line.startswith(b'[l1 dcache'):
                n_wb += 1
                # A complete non-plain drop is worth a row. Lines glued into
                # the harness verdict are truncated before the `freed by`
                # reason and are observer artifacts, not write-buffer errors.
                if (b'freed by' in line and b'plain drop' not in line and b'*** ' not in line):
                    run.ev('wbuf', 'wbuf.drop', exact=False, raw=line.decode('utf-8', 'replace'))
                if b'*** ' not in line:
                    continue
                # the harness verdict (stderr) glued behind a cut record: fall
                # through to the verdict parser
            if line.startswith(b'[boot]'):
                n_boot += 1
                continue
            i = line.find(b'[l1 dcache wbuffer]')
            if i > 0:             # a raw UART character glued in front of a record
                n_wb += 1
                continue
            m = RE_STAMP.match(line)
            s = line.decode('utf-8', 'replace').rstrip('\n')
            if not s.startswith('[hang]'):
                hang_close()
            if m:                 # [cycle] %Warning / %Error
                run.set_cyc(int(m.group(1)))
                body = s[m.end():]
                if 'Response Errored' in body:
                    kv = dict(RE_KV.findall(body))
                    ch = 'r' if 'R Response' in body else 'b'
                    if 'addr' in kv:
                        a = int(kv['addr'], 16)
                        reg = soc_region(a)
                        sub = reg if reg in ('va-alias', 'hole') else f'dev.{reg}'
                        run.ev('axi', f'axi.{ch}.{sub}', addr=hx(kv['addr']),
                               aux=f"resp={kv.get('resp')} id={kv.get('id')}", raw=s)
                    else:
                        run.ev('axi', f'axi.{ch}.untagged', raw=s)
                elif '%Error' in body or '%Fatal' in body:
                    mm = re.search(r'%(?:Error|Fatal): ([\w\.]+):(\d+): Assertion failed in (\S+): (.*)', body)
                    if mm:
                        c = RE_SCOPE_CORE.search(mm.group(3))
                        run.ev('assert', f'assert.{mm.group(1)}:{mm.group(2)}',
                               core=int(c.group(1)) if c else None,
                               aux=mm.group(3).rsplit('.', 1)[-1],
                               detail={'scope': mm.group(3), 'msg': mm.group(4)}, raw=s)
                    else:
                        run.ev('assert', 'assert.other', raw=s)
                else:
                    run.ev('warn', 'warn.other', raw=s)
                continue
            if s.startswith('[PRF_RAW] '):
                kv = dict(RE_KV.findall(s))
                if (all(kv.get(k, '').isdecimal() for k in ('cyc', 'port', 'tid', 'prs'))
                        and re.fullmatch(r'0x[0-9a-fA-F]+', kv.get('pc', ''))
                        and kv.get('src') in ('rs1', 'rs2')):
                    run.set_cyc(int(kv['cyc']))
                    run.ev('prf', 'prf.raw', core=core_of(s), pc=hx(kv['pc'][2:]),
                           aux=f"{kv['src']} prs={kv['prs']} tid={kv['tid']} port={kv['port']}",
                           detail=kv, raw=s)
            elif s.startswith('STORAMIC_CKPT_STATE'):
                # Native checkpoint observability from g6lc_testharness.sv.
                # `t` is the model cycle/time value printed by the RTL; keep
                # every state transition and additionally expose direct error
                # evidence as a separate queryable fault class.
                kv = dict(RE_KV.findall(s))
                cyc = int(kv.get('t', run.cycle))
                run.set_cyc(cyc)
                parts = s.split()
                tag = parts[1] if len(parts) > 1 else '?'
                err = (kv.get('error') == '1' or kv.get('rec_failed') == '1' or
                       bool(kv.get('errors', '000').strip('0')))
                aux = (f"tag={tag} initialized={kv.get('initialized')} valid={kv.get('valid')} "
                       f"generation={kv.get('generation')} locked={kv.get('locked')} "
                       f"busy={kv.get('busy')} phase={kv.get('phase')}")
                run.ev('storamic', 'storamic.ckpt.error' if err else 'storamic.ckpt.state',
                       aux=aux, detail=kv, raw=s)
            elif s.startswith('[preload] ckpt'):
                kv = dict(RE_KV.findall(s))
                cyc = int(kv.get('t', run.cycle))
                run.set_cyc(cyc)
                run.ev('storamic', 'storamic.preload', aux=f"bytes={kv.get('bytes')}",
                       detail=kv, raw=s)
            elif s.startswith('[ptw-err]'):
                kv = dict(RE_KV.findall(s))
                run.set_cyc(int(kv.get('t', run.cycle)))
                a = int(kv['vaddr'], 16)
                kind = 'fetch' if kv.get('instr') == '1' else 'data'
                run.ev('ptw', f'ptw.{kind}.{va_class(a)}', core=core_of(s), hart=int(kv.get('hart', 0)),
                       addr=hx(kv['vaddr']), aux=f"lvl={kv.get('lvl')} satp={kv.get('satp_ppn')}", raw=s)
            elif s.startswith('[mmu-ife]'):
                kv = dict(RE_KV.findall(s))
                run.set_cyc(int(kv.get('t', run.cycle)))
                run.ev('ife', f"ife.priv{kv.get('priv')}.cause{kv.get('cause')}", core=core_of(s),
                       hart=int(kv.get('fetch_hart', 0)), addr=hx(kv['fetch_va']),
                       aux=f"itlb_hit={kv.get('itlb_hit')} ptw_err={kv.get('ptw_err')} "
                           f"ptw_act={kv.get('ptw_act')} walk_instr={kv.get('walk_instr')}", raw=s)
            elif s.startswith('[hang]'):
                if s.startswith('[hang] cyc='):
                    hang_close()
                    hang = [int(RE_KV.search(s).group(2)), [s[7:]]]
                elif hang:
                    hang[1].append(s[7:])
            elif s.startswith('[lu-replay] '):
                kv = dict(RE_KV.findall(s))
                # Older MC models print no core or hart here. A TID alone
                # cannot identify either, even next to a scoped heartbeat.
                if (kv.get('cyc', '').isdigit() and kv.get('tid', '').isdigit() and
                        all(re.fullmatch(r'[0-9a-fA-F]+', kv.get(k, '')) for k in ('pc', 'vaddr'))):
                    run.set_cyc(int(kv['cyc']))
                    run.ev('replay', 'replay.lu', core=core_of(s), hart=_kvi(kv, 'hart', None),
                           pc=hx(kv['pc']), addr=hx(kv['vaddr']), aux='tid=' + kv['tid'], raw=s)
            elif s.startswith('[stall-census]'):
                kv = dict(RE_KV.findall(s))
                cyc = int(kv.get('cyc', run.cycle))
                run.set_cyc(cyc)
                kind = s.split()[1]
                if ' mem: ' in s:
                    # the mem line carries at=gen_core[N] and follows its core's hart lines
                    c_ = core_of(s)
                    flush_pending_census(c_)
                    # Match the core and sample kind, not just the last hart
                    # printed at this cycle. Store the shared counters once.
                    key = kind if c_ is None else f'{kind}.core{c_}'
                    for idx in range(len(run.census) - 1, -1, -1):
                        c = run.census[idx]
                        if c[0] == cyc and c[2] == key:
                            counters = tuple(_kvi(kv, field, None) for field in
                                             ('flush_cyc', 'lu_replay', 'mem_viol', 'ldbuf_full'))
                            run.census[idx] = c[:5] + counters + c[9:]
                            break
                else:
                    hart = int(kv.get('hart', 0))
                    c_ = core_of(s)
                    ret_ = int(kv.get('ret', 0))
                    ipc_ = float(kv.get('ipc', 0))
                    run.census.append((cyc, hart, kind if c_ is None else f'{kind}.core{c_}',
                                       ret_, ipc_,
                                       None, None, None, None, s[:1500]))
                    if c_ is None:
                        pending_census.append((len(run.census) - 1, kind, cyc, hart, ret_, ipc_))
                    else:
                        t = run.threads.setdefault((c_, hart), {})
                        t.update(retired=ret_, ipc=ipc_, last_cycle=cyc)
            elif s.startswith(('[l2-stall]', '[coh-stall]', '[xbar-ar-stall]', '[xbar-aw-stall]',
                               '[dcache-stall]')):
                kv = dict(RE_KV.findall(s))
                if 'cyc' in kv and kv['cyc'].isdigit():
                    run.set_cyc(int(kv['cyc']))
                tag_ = s[1:s.index(']')]
                why = s.split()[1] if tag_ in ('l2-stall', 'coh-stall') else ''
                if tag_ == 'l2-stall':
                    et = 'stall.l3' if 'i_l3' in s else 'stall.l2'
                    et += '.mshr' if ' mshr[' in s else '.fsm'
                elif tag_ == 'coh-stall':
                    mslot = re.search(r' (ar|aw|inv)\[\d+\]', s)
                    et = 'stall.coh.' + (mslot.group(1) if mslot else 'hub')
                elif tag_ == 'dcache-stall':
                    et = 'stall.dcache'
                else:
                    ch = tag_.split('-')[1]
                    blk = ('full' if kv.get('full') == '1' else
                           'selocc' if (kv.get('selocc') == '1' and
                                        kv.get('lkupsel') != kv.get(ch + 'sel')) else
                           'slave' if kv.get(ch) == '0' else 'other')
                    et = f'stall.xbar.{ch}.{blk}'
                line_ = kv.get('line') or kv.get('addr')
                run.ev('stall', et, core=core_of(s), addr=hx(line_) if line_ else None,
                       aux=why or None, detail=kv, raw=s)
            elif s.startswith('[seq-gap]'):
                kv = dict(RE_KV.findall(s))
                run.set_cyc(int(kv.get('t', run.cycle)))
                run.ev('seqgap', 'seqgap', core=core_of(s),
                       addr=hx(kv['front']) if 'front' in kv else None,
                       pc=hx(kv['redpc']) if 'redpc' in kv else None, aux=f"src={kv.get('src')}", raw=s)
            elif s.startswith('[pubc] t='):
                kv = dict(RE_KV.findall(s))
                run.set_cyc(_kvi(kv, 't', run.cycle))
                run.ev('stall', 'stall.lu_pub', core=core_of(s),
                       aux=f"st={kv.get('st')} lsu_rdy={kv.get('lsu_rdy')}",
                       detail=kv, raw=s)
            elif s.startswith('[relstall] t='):
                kv = dict(RE_KV.findall(s))
                cyc = _kvi(kv, 't', run.cycle)
                run.set_cyc(cyc)
                if not run.rows or run.rows[-1][1] != cyc or run.rows[-1][6] != 'stall.lsq_rel':
                    run.ev('stall', 'stall.lsq_rel', core=core_of(s),
                           aux=f"ldid={kv.get('ldid')} unres={kv.get('unres')}",
                           detail=kv, raw=s)
            elif s.startswith('[snapshot] '):
                kv = dict(RE_KV.findall(s))
                cyc = _kvi(kv, 'cycle', run.cycle)
                run.set_cyc(cyc)
                kind_s = 'saved' if ' saved ' in s else ('restored' if ' restored ' in s else 'other')
                run.ev('snapshot', f'snapshot.{kind_s}',
                       aux=f"cycle={cyc}", detail=kv, raw=s)
                if kind_s == 'saved' and run.verdict is None:
                    run.verdict = 'saved'
            elif s.startswith('[tlb]'):
                kv = dict(RE_KV.findall(s))
                mk = re.search(r' c=\d+ (\w+)', s)
                c = RE_SCOPE_CORE.search(s)
                tk = mk.group(1) if mk else ('MULTI_ENTRY' if 'tlb_dump_multi' in s else '?')
                run.ev('tlb', f"tlb.{tk}", exact=False,
                       core=int(c.group(1)) if c else None,
                       addr=kv.get('vpn') or kv.get('va'), aux=f"c={kv.get('c')}",
                       detail=kv, raw=s)
            elif s.startswith('[cycprog]'):
                # +smt_cyc_progress heartbeat (sb_lifecycle.sv): per-core/per-hart
                # retired + last_pc every N cycles on notrace kernel-length runs.
                # Emits a queryable progress event and refreshes the thread row so
                # `threads`/`profile` reflect live boot position, not just endpoint.
                kv = dict(RE_KV.findall(s))
                cyc = _kvi(kv, 'cyc', run.cycle)
                run.set_cyc(cyc)
                c_ = core_of(s)
                hart = _kvi(kv, 'hart')
                ret = _kvi(kv, 'retired')
                pcv = kv.get('last_pc')
                pcm = re.match(r'[0-9a-fA-F]+', pcv) if pcv else None
                run.ev('progress', 'progress.cycprog', core=c_, hart=hart,
                       pc=hx(pcm.group(0)) if pcm else None,
                       aux=f"retired={ret}", detail={'retired': ret, 'cyc': cyc}, raw=s)
                t = run.threads.setdefault((c_, hart), {})
                t.update(retired=ret, last_cycle=cyc, ipc=round(ret / cyc, 3) if cyc > 0 else None)
            elif s.startswith('[equiv]') or s.startswith('*** [mc_') or s.startswith('[lsq-ev-miss]'):
                sec = s.split(']')[0].strip('*[ ')
                name = s.split(']', 1)[1].strip()
                for k, v in RE_KV.findall(name):
                    run.kvs.append((sec, f"{name.split(':')[0].strip()[:60]}:{k}" if sec == 'equiv' else k, v))
                mg = re.search(r'core (\d+) max retirement gap (\d+) cycles \(limit \d+, wfi=(\d+)\)', s)
                if mg:
                    t = run.threads.setdefault((int(mg.group(1)), None), {})
                    t.update(max_gap=int(mg.group(2)), wfi=int(mg.group(3)))
                if 'mc_verdict' in s:
                    run.ev('verdict', 'verdict.mc', exact=False, aux=name[:120], raw=s)
                    run.peer_held |= name.startswith('HELD:')
                    run.peer_failed |= name.startswith('FAIL:')
                    pm = re.search(r'program exit code (\d+)', s)
                    if pm:
                        run.prog_exit = int(pm.group(1))
            elif '*** SUCCESS ***' in s or '*** FAILED ***' in s:
                mv = re.search(r'\*\*\* (SUCCESS|FAILED) \*\*\* \(tohost = (\S+)\) after (\d+) cycles(.*)', s)
                if mv:
                    budget_out = 'budget' in mv.group(4)
                    if budget_out:
                        # Split the old blanket 'wedged': a cycle-budget exit is a
                        # true wedge only with stall/assert evidence. A clean run
                        # that simply ran out of cycles while every core still
                        # retired is 'incomplete' (needs a larger budget), not a
                        # deadlock. idle.wfi/seqgap/budget-tail are not wedge proof.
                        wedged = has_wedge_evidence(run.rows)
                        run.verdict = 'wedged' if wedged else 'incomplete'
                    else:
                        run.verdict = ('pass' if mv.group(1) == 'SUCCESS'
                                       else f'fail(tohost={mv.group(2)})')
                    run.set_cyc(int(mv.group(3)))
                    run.ev('verdict', 'verdict.tohost', aux=run.verdict, raw=s)
            elif '*** TERMINATED (SIGTERM) ***' in s:
                mv = re.search(r'after (\d+) cycles', s)
                if mv:
                    run.set_cyc(int(mv.group(1)))
                run.verdict = 'stopped'
                run.ev('verdict', 'verdict.sigterm', aux=run.verdict, raw=s)
            elif line.startswith(b'[uart] ') and b'uart_bytes=' not in line:
                continue
            elif s.startswith('[uart'):
                n_other += 1
            else:
                n_other += 1
        hang_close()
        flush_pending_census(None)
        if ubuf:
            uart_line(bytes(ubuf), ucyc)

    # The model's final block can print a peer failure after the ELF exit.
    # A held-only directed test can pass the ELF check, never an SMP boot.
    if run.verdict in ('pass', 'fail(tohost=125)') and run.peer_failed:
        run.verdict = 'fail(mc-peer)'
    elif (run.kind == 'training' and run.verdict == 'fail(tohost=125)' and
          run.peer_held and run.prog_exit == 0):
        run.verdict = 'trained-held'
    elif (run.kind in ('smoke', 'probe') and run.verdict == 'fail(tohost=125)' and
          run.peer_held and run.prog_exit is not None):
        run.verdict = 'pass' if run.prog_exit == 0 else f'fail(progExit={run.prog_exit})'

    run.counts = {'wbuffer_dropped': n_wb, 'boot_lines': n_boot, 'unclassified_lines': n_other}


# ------------------------------- RVFI ------------------------------------
def rvfi_bisect(path, target):
    size = os.path.getsize(path)
    a, b = 0, size
    with open(path, 'rb') as f:
        while b - a > 1 << 15:
            mid = (a + b) // 2
            f.seek(mid)
            f.readline()
            stamp = None
            for _ in range(200):
                ln = f.readline()
                if not ln:
                    break
                m = RE_RVFI_CYC.search(ln)
                if m:
                    stamp = int(m.group(1))
                    break
            if stamp is None or stamp >= target:
                b = mid
            else:
                a = mid
    return a


def _rvfi_rows(path, lo, hi, core):
    """Retired instructions stamped in [lo, hi]."""
    try:
        off = rvfi_bisect(path, lo)
    except OSError:
        return
    with open(path, 'rb') as f:
        f.seek(off)
        if off:  # A nonzero bisection offset can land inside a line.
            f.readline()
        cur = None
        for ln in f:
            if ln.startswith((b'core ', b'core\t')):
                if cur and lo <= cur[0] <= hi:
                    yield tuple(cur)
                # INTERRUPT has no hart identity. Its tail is not the prior writeback.
                m = RE_RVFI_HEAD.match(ln)
                if not m or m.group(4) is None:
                    cur = None
                    continue
                cyc = int(m.group(4))
                if cyc > hi:
                    return
                cur = [cyc, core, int(m.group(1)), None, hx(m.group(2).decode()),
                       m.group(3).decode(), None, None, None, None]
            elif cur:
                t = RE_RVFI_TAIL.match(ln)
                if t:
                    cur[3] = int(t.group(1))
                    if t.group(2):
                        cur[6] = int(t.group(2))
                        cur[7] = hx(t.group(3).decode())
                    if t.group(4):
                        cur[8] = hx(t.group(4).decode())
                        cur[9] = hx(t.group(5).decode()) if t.group(5) else None
        if cur and lo <= cur[0] <= hi:
            yield tuple(cur)


def rvfi_read(path, lo, hi, cap, core, *, anchor=None):
    """Keep the nearest context on each side; profile reads keep the first rows."""
    if cap <= 0:
        return []
    rows = _rvfi_rows(path, lo, hi, core)
    if anchor is None:
        return list(islice(rows, cap))
    before = deque(maxlen=cap)
    after = []
    for row in rows:
        if row[0] <= anchor:
            before.append(row)
        else:
            after.append(row)
            if len(after) == cap:
                break
    # The requested interval is four parts history to one part follow-up.
    # Give unused capacity to the other side, retaining same-cycle port order.
    n = min(len(before), max(cap - len(after), cap - cap // 5))
    return list(before)[len(before) - n:] + after[:cap - n]


def rvfi_files(run_out, test):
    for base in (run_out / test, run_out):
        fs = sorted(base.glob('trace_rvfi_hart_*.dasm'))
        files = [(int(m[1], 16), p) for p in fs
                 if (m := re.fullmatch(r'trace_rvfi_hart_([0-9a-fA-F]+)\.dasm', p.name))]
        if files:
            return files
    return []


def since_ack_of(aux):
    m = re.search(r'since_ack=(\d+)', aux or '')
    return int(m.group(1)) if m else None


def has_wedge_evidence(rows):
    # hd_print is also a periodic IQ probe, even on a commit edge.
    return any(r[5] == 'assert' or
               (r[5] == 'hang' and r[6].startswith('hang.') and
                (since_ack_of(r[9]) or 0) >= MIN_HANG_ACK_GAP) for r in rows)


def rvfi_offset(value):
    m = re.fullmatch(r'(unscoped|[0-9]+):([0-9]+)', value)
    if not m:
        raise argparse.ArgumentTypeError('expected CORE:DELTA or unscoped:DELTA')
    return (None if m[1] == 'unscoped' else int(m[1])), int(m[2])


def analyze_run_events(db, run_id):
    """Derive the evidence bucket of every event after one run is ingested.

    The raw event table intentionally stays close to the log. This table adds
    the second-pass distinctions used by the boot taxonomy: idle versus real
    commit-gap evidence, periodic observer samples versus monotonic wedges,
    budget-end state dumps versus age-based stalls, and complete write-buffer
    records versus lines truncated by the harness verdict stream.
    """
    rows = db.execute(
        'SELECT id,seq,cycle,class,etype,core,hart,pc,aux,raw FROM event WHERE run_id=? ORDER BY cycle,seq',
        (run_id,)).fetchall()
    verdict, cores, harts = db.execute(
        'SELECT verdict, cores, harts FROM run WHERE id=?', (run_id,)).fetchone() or (None, None, None)
    db.execute('DELETE FROM event_analysis WHERE run_id=?', (run_id,))

    # Hart numbers and cycles are core-local. A sibling's progress cannot
    # resolve this head's gap. Never mix final samples with periodic ones.
    census_by_hart = {}
    for kind, cyc, hart, mret in db.execute(
        "SELECT kind, cycle, hart, MAX(ret) FROM census WHERE run_id=? "
        "AND (kind='periodic' OR kind GLOB 'periodic.core[0-9]*') "
        "AND ret IS NOT NULL GROUP BY kind, hart, cycle ORDER BY cycle",
        (run_id,)):
        if kind == 'periodic':
            if cores not in (None, 1):
                continue
            core = 0
        else:
            suffix = kind.removeprefix('periodic.core')
            if not suffix.isdecimal():
                continue
            core = int(suffix)
        census_by_hart.setdefault((core, hart), []).append((cyc, mret))

    def retired_after(core, hart, last_cyc):
        if (core is None and cores not in (None, 1)) or (hart is None and harts not in (None, 1)):
            return False
        matches = [pts for (c, h), pts in census_by_hart.items()
                   if (core is None or c == core) and (hart is None or h == hart)]
        if len(matches) != 1:
            return False
        pts = matches[0]
        after = [(c, r) for c, r in pts if c > last_cyc]
        if len(after) < 2:
            return False
        # Require at least one full census interval after the hang and strict
        # retirement growth across distinct later cycles.
        return after[-1][0] > after[0][0] and after[-1][1] > after[0][1]

    hang_series = {}
    for r in rows:
        eid, _seq, cyc, cls, et, core, hart, pc, aux, _raw = r
        if cls == 'hang' and not et.startswith('idle.') and et != 'gap.no_head':
            key = (core, hart, et, pc)
            hang_series.setdefault(key, []).append((eid, cyc, since_ack_of(aux)))
    series_stats = {}
    series_resolved = {}
    for key, vals in hang_series.items():
        core, hart, _et, _pc = key
        acks = [a for _eid, _cyc, a in vals if a is not None]
        cycles = [cyc for _eid, cyc, _a in vals]
        last_cyc = max(cycles) if cycles else 0
        stats = (len(vals), max(acks) if acks else 0,
                 (last_cyc - min(cycles)) if cycles else 0)
        res_later = (stats[1] < 100000) and retired_after(core, hart, last_cyc)
        for eid, _cyc, _a in vals:
            series_stats[eid] = stats
            series_resolved[eid] = res_later

    # A run that ultimately reaches shell/pass proves that its earlier non-idle
    # commit gaps resolved. They remain performance/context evidence, but they
    # are not terminal liveness candidates.
    resolved_boot = verdict in ('shell', 'pass')
    out = []
    for eid, _seq, _cyc, cls, et, core, hart, pc, aux, raw in rows:
        since = since_ack_of(aux)
        nseries = maxack = span = None
        note = None
        if cls == 'hang':
            if et.startswith('idle.'):
                bucket, evidence = 'benign', et
            elif et == 'gap.no_head':
                bucket, evidence = 'unknown', 'gap.no_head'
            else:
                nseries, maxack, span = series_stats.get(eid, (1, since or 0, 0))
                note = f'series n={nseries} max_ack={maxack} span={span}'
                if resolved_boot or series_resolved.get(eid, False):
                    bucket, evidence = 'context-noise', 'hang-resolved'
                elif since is not None and since < MIN_HANG_ACK_GAP:
                    bucket, evidence = 'observer-artifact', 'hang-sample'
                elif maxack >= 100000:
                    bucket, evidence = 'primary-candidate', 'hang-persistent'
                elif maxack >= 10000 and nseries >= 3 and span >= 5000:
                    bucket, evidence = 'primary-candidate', 'hang-persistent-candidate'
                elif maxack >= MIN_HANG_ACK_GAP or (since is not None and since >= MIN_HANG_ACK_GAP):
                    bucket, evidence = 'primary-candidate', 'hang-unresolved'
                else:
                    bucket, evidence = 'observer-artifact', 'hang-sample'
        elif cls == 'stall':
            if (aux or '') == 'final':
                bucket, evidence = 'observer-artifact', 'terminal-state'
            elif 'age' in (aux or ''):
                bucket, evidence = 'context-noise', 'age-stall'
            else:
                bucket, evidence = 'context-noise', 'live-stall'
        elif cls == 'wbuf':
            if 'plain drop' in raw:
                bucket, evidence = 'observer-artifact', 'diagnostic-plain'
            elif 'freed by' in raw:
                bucket, evidence = 'primary-candidate', 'diagnostic-nonplain'
            else:
                bucket, evidence = 'observer-artifact', 'diagnostic-truncated'
        elif cls == 'axi':
            if et.endswith('.untagged'):
                bucket, evidence = 'observer-artifact', 'harness-untagged'
            else:
                bucket, evidence = 'context-noise', 'addressed-bus-error'
        elif cls in ('ptw', 'ife', 'seqgap'):
            bucket, evidence = 'context-noise', 'boot-baseline'
        elif cls == 'assert':
            bucket, evidence = 'primary-candidate', 'model-assert'
        elif cls == 'prf':
            bucket, evidence = 'primary-candidate', 'prf-read-before-write'
        elif cls == 'replay':
            bucket, evidence = 'context-noise', et
        elif cls == 'progress':
            bucket, evidence = 'progress', 'progress'
        elif cls == 'snapshot':
            bucket, evidence = 'progress', et
        elif cls == 'storamic':
            bucket, evidence = (('primary-candidate', 'storamic-error')
                                if et == 'storamic.ckpt.error' else ('progress', et))
        elif cls == 'verdict':
            bucket, evidence = 'verdict', 'verdict'
        elif cls == 'tlb':
            bucket, evidence = 'context-noise', 'tlb-trace'
        else:
            bucket, evidence = 'unknown', 'observed'
        out.append((eid, run_id, since, nseries, maxack, span, bucket, evidence, note))
    db.executemany('INSERT INTO event_analysis VALUES(?,?,?,?,?,?,?,?,?)', out)


def analyze_events(db, only_missing=False):
    q = 'SELECT id FROM run'
    if only_missing:
        q += ' WHERE NOT EXISTS (SELECT 1 FROM event_analysis a WHERE a.run_id=run.id)'
    for (rid,) in db.execute(q).fetchall():
        analyze_run_events(db, rid)


def pick_anchors(db, run_id, per_type):
    """Events worth RVFI context: every assert/hang/verdict, and the first
    `per_type` plus the last of every other error type."""
    rows = db.execute("SELECT id, cycle, class, etype, core FROM event WHERE run_id=? AND cycle_exact=1 "
                      "AND class NOT IN ('tlb','warn') ORDER BY cycle", (run_id,)).fetchall()
    by = {}
    for r in rows:
        by.setdefault(r[3], []).append(r)
    out = []
    for lst in by.values():
        if lst[0][2] in ('assert', 'verdict') or lst[0][3].startswith('hang.'):
            out += lst[:64]
        else:
            out += lst[:per_type] + lst[-1:]
    return sorted(set(out), key=lambda r: r[1])


def ingest_run(db, tag, test, kind, log, out_dir, meta, args):
    st = log.stat()
    offsets = getattr(args, 'rvfi_offsets', {})
    uart_txt = out_dir / 'uart.txt'
    inputs = None
    if kind in ('witness', 'snapshot'):
        # A worker can publish the final receipt or UART after the last log write.
        uart_stat = uart_txt.stat() if uart_txt.is_file() else None
        inputs = json.dumps(['uart-v2', meta, (uart_stat.st_size, uart_stat.st_mtime_ns) if uart_stat else None],
                            sort_keys=True)
    row = db.execute('SELECT id, log_bytes, log_mtime, verdict, log_path FROM run WHERE tag=? AND test=?',
                     (tag, test)).fetchone()
    if row and row[1:3] == (st.st_size, st.st_mtime) and row[4] == str(log) and not args.force:
        if offsets:
            raise ValueError(f'{tag}/{test}: use --force to recalibrate an existing import')
        expired = (row[3] == 'running' and meta.get('snap_state') != 'running'
                   and time.time() - st.st_mtime >= LIVE_LOG_FRESH_S)
        if not expired and (inputs is None or db.execute(
                "SELECT value FROM kv WHERE run_id=? AND section='import' AND key='inputs'",
                (row[0],)).fetchone() == (inputs,)):
            print(f'  = {tag}/{test}: unchanged')
            return
    if row:
        for t in ('event_analysis', 'event', 'census', 'uart', 'rvfi', 'pc_sample', 'kv', 'thread'):
            db.execute(f'DELETE FROM {t} WHERE run_id=?', (row[0],))
        db.execute('DELETE FROM run WHERE id=?', (row[0],))
    t0 = time.time()
    run = Run(tag, test, kind, log, meta)
    if kind == 'build_fail':
        run.verdict = 'build_fail'
        err_txt = log.read_text(errors='replace').strip()[:400]
        run.ev('verdict', 'verdict.build_fail', exact=False, aux='gcc_build_fail', raw=err_txt)
    else:
        parse_log(run)
    if meta.get('oracle') in ('oracle_ok', 'oracle_bad') and run.verdict and (
            run.verdict == 'pass' or run.verdict.startswith('fail(')):
        run.verdict = meta['oracle']
    if meta.get('ckpt_pass') is False:
        why = re.sub(r'[^A-Za-z0-9_.=-]+', '-', str(meta.get('ckpt_why') or 'failed')).strip('-')[:80]
        run.verdict = f'fail(storamic-{why or "failed"})'
    elif meta.get('ckpt_pass') is True and run.verdict in (None, 'pass'):
        run.verdict = 'pass'
    # An abort can end an IPC log before HTIF prints a banner. The runner
    # may still have a stale 'pass' or 'in-flight' receipt for the test.
    if kind in ('smoke', 'probe', 'training') and any(row[5] == 'assert' for row in run.rows):
        run.verdict = 'fail(model-assert)'
    if run.verdict is None and kind not in ('witness', 'snapshot'):
        # no harness end-of-test line: a runner wall-clock kill ('timeout') or
        # a log still being written. Never a pass.
        run.verdict = {'timeout': 'killed(wall)', 'build_fail': 'build_fail',
                       'skipped_model_topology': 'skipped_model_topology'}.get(
            meta.get('state'), 'no-verdict')
    rev = re.search(r'(rfix\d+[a-z]*|r\d+[a-z0-9]*)', tag)
    cur = db.execute(
        'INSERT INTO run(tag,test,kind,rev,int_tag,model_sha,elf,argv,budget,log_path,log_bytes,log_mtime,'
        'last_cycle,verdict,ingested_utc) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        (tag, test, kind, rev.group(1) if rev else None, meta.get('intTag'), meta.get('modelSha256'),
         meta.get('elf'), json.dumps(meta.get('argv')), int(meta.get('budget') or 0), str(log),
         st.st_size, st.st_mtime, run.max_cycle, run.verdict,
         time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())))
    rid = cur.lastrowid
    db.executemany('INSERT INTO event(run_id,seq,cycle,cycle_exact,core,hart,class,etype,addr,pc,aux,detail,raw)'
                   ' VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)', [(rid,) + r for r in run.rows])
    db.executemany('INSERT INTO census VALUES(?,?,?,?,?,?,?,?,?,?,?)', [(rid,) + c for c in run.census])
    db.executemany('INSERT INTO kv VALUES(?,?,?,?)',
                   [(rid, s, k, v) for s, k, v in run.kvs] +
                   [(rid, 'count', k, str(v)) for k, v in run.counts.items()])
    # UART text comes from the model log (cycle-attributed); uart.txt only
    # decides the boot verdict. uart.txt is the authoritative capture: the
    # model-log '[uart] <char>' scan is preferred for its cycle attribution,
    # but a degenerate scan (a stray match in a probe-dominated log, e.g. the
    # 11 GiB nobc-boot log yielding a single 'u') must not suppress it —
    # fall back whenever the scan holds under a quarter of uart.txt's lines.
    if kind in ('witness', 'snapshot'):
        db.execute("INSERT INTO kv VALUES(?, 'import', 'inputs', ?)", (rid, inputs))
        verdict_uart = run.uart
        if uart_txt.is_file():
            txt_rows = []
            for t in (l.strip() for l in uart_txt.read_text(errors='replace').splitlines()):
                if t:
                    m = RE_KTIME.match(t)
                    txt_rows.append((len(txt_rows) + 1, None,
                                     float(m.group(1)) if m else None, t))
            if txt_rows:
                verdict_uart = txt_rows
            if len(run.uart) * 4 < len(txt_rows):
                run.uart = txt_rows
        uart_text = '\n'.join(u[3] for u in verdict_uart)
        storamic_witness = ('storamic' in tag.lower() or
                            any('storamic' in str(a).lower() for a in (meta.get('argv') or [])))
        storamic_error = any(r[5] == 'storamic' and r[6] == 'storamic.ckpt.error'
                             for r in run.rows)
        storamic_preload = any(r[5] == 'storamic' and r[6] == 'storamic.preload'
                               for r in run.rows)
        has_wedge = has_wedge_evidence(run.rows)
        if meta.get('snap_cycle') and meta['snap_cycle'] > run.max_cycle:
            run.set_cyc(int(meta['snap_cycle']))
        if (storamic_witness or meta.get('snap_state') == 'exported') and storamic_error:
            run.verdict = 'fail(storamic-checkpoint-error)'
        elif any('Kernel panic' in u[3] or 'Oops' in u[3] or 'BUG:' in u[3] for u in run.uart + verdict_uart):
            run.verdict = 'kernel-error'
        elif (kind == 'snapshot' and meta.get('export_verified') and run.peer_held
              and not run.peer_failed and run.prog_exit == 0 and not has_wedge
              and run.verdict == 'fail(tohost=125)'):
            # The boot hart exported a sealed image, not an SMP boot pass.
            run.verdict = 'exported'
        elif (run.peer_held or run.peer_failed or
              run.verdict in ('fail(tohost=125)', 'fail(tohost=126)', 'fail(tohost=127)')):
            # Neither a UART milestone nor a zero program-exit field clears
            # missing peers. Keep explicit failures, wedges and budget exits.
            if run.verdict in (None, 'pass'):
                run.verdict = 'incomplete'
        elif re.search(r'\bRESVAL_(?:\w+ FAIL\b|RUN_RC=[1-9]\d*\b|(?:END|SUMMARY:)[^\n]*\bfail=[1-9]\d*\b)', uart_text):
            run.verdict = 'fail(resume-bun)'
        elif (test == 'resume' and meta.get('snap_state') != 'error'
              and run.verdict in (None, 'pass', 'stopped', 'incomplete')
              and re.search(r'\bRESVAL_BEGIN .*?\bRESVAL_END pass=[1-9]\d* fail=0\b.*?\bRESVAL_RUN_RC=0\b',
                            uart_text, re.S)):
            run.verdict = 'pass'
        elif (meta.get('snap_state') != 'error' and run.verdict in (None, 'pass', 'stopped', 'incomplete')
              and any('RESVAL_ALL_PASS' in u[3] or
                      ('RESVAL_SUMMARY:' in u[3] and 'fail=0' in u[3]) for u in verdict_uart)):
            run.verdict = 'pass'
        elif meta.get('snap_state') == 'saved' or run.verdict == 'saved':
            run.verdict = 'saved'
        elif meta.get('snap_state') == 'recovered':
            run.verdict = 'pass'
        elif any('G6LC_LINUX_SHELL' in u[3] or
                 'G6LC_OPENWRT_READY' in u[3] or
                 'Please press Enter to activate this console' in u[3] or
                 "can't access tty" in u[3] for u in verdict_uart):
            run.verdict = 'shell'
        elif any(' as init process' in u[3] or
                 'init: Console is alive' in u[3] or
                 'procd:' in u[3] for u in verdict_uart):
            run.verdict = 'userspace'
        elif (run.verdict and run.verdict.startswith('fail(tohost=') and
              any('Linux version' in u[3] for u in run.uart) and
              not any('reboot:' in u[3] or 'poweroff' in u[3].lower() for u in run.uart)):
            try:
                exit_code = int(run.verdict[len('fail(tohost='):-1], 0)
            except ValueError:
                exit_code = 0
            # Linux never intentionally completes through the bare-metal HTIF
            # handshake in these witnesses. Large odd values at the legacy
            # tohost page are copied data/memory reuse, not test verdicts.
            if exit_code > 255:
                run.verdict = 'fail(tohost-memory-overwrite)'
        elif (storamic_witness and not storamic_preload and
              run.max_cycle is not None and run.max_cycle >= 100000):
            run.verdict = 'fail(storamic-boot-not-ready)'
        elif kind == 'snapshot' and meta.get('snap_state') == 'error':
            err_msg = str(meta.get('snap_error') or '')
            if has_wedge:
                run.verdict = 'wedged'
            elif 'exited 124' in err_msg or 'exited 143' in err_msg or 'exited -15' in err_msg:
                run.verdict = 'stopped'
            else:
                run.verdict = 'fail(snapshot-error)'
        elif run.verdict is None:
            # No terminal marker and no shell/userspace milestone. If the
            # log is still being written the run is live — 'running' until
            # a verdict or milestone lands; a stale log stays 'no-shell'.
            try:
                log_age = time.time() - log.stat().st_mtime
            except OSError:
                log_age = float('inf')
            if meta.get('snap_state') == 'running' or log_age < LIVE_LOG_FRESH_S:
                run.verdict = 'running'
            elif has_wedge:
                run.verdict = 'wedged'
            else:
                run.verdict = 'no-shell'
        db.execute('UPDATE run SET verdict=? WHERE id=?', (run.verdict, rid))
        db.execute('UPDATE run SET last_cycle=? WHERE id=?', (run.max_cycle, rid))
    db.executemany('INSERT INTO uart VALUES(?,?,?,?,?)', [(rid,) + u for u in run.uart])
    files = rvfi_files(log.parent if kind == 'training' else out_dir, test)
    harts = sorted({h for (_, h) in run.threads if h is not None}) or [0]
    for (core, hart), t in sorted(run.threads.items(), key=lambda kv: str(kv[0])):
        db.execute('INSERT INTO thread VALUES(?,?,?,?,?,?,?,?)',
                   (rid, core, hart, t.get('retired'), t.get('ipc'), t.get('last_cycle'),
                    t.get('max_gap'), t.get('wfi')))
    observed_cores = {c for c, _ in run.threads if c is not None}
    db.execute('UPDATE run SET cores=?, harts=? WHERE id=?',
               (len(observed_cores) or max(1, len(files)), len(harts), rid))
    analyze_run_events(db, rid)
    # RVFI context around the anchors
    n_rv = 0
    if files and args.window:
        nh = max(1, len(harts))
        for (eid, cyc, cls, et, core) in pick_anchors(db, rid, args.anchors):
            # These clocks count local enabled edges, unlike model-time verdicts.
            if (cls in ('hang', 'prf') or et in ('progress.cycprog', 'replay.lu')) and core in offsets:
                cyc += offsets[core]
                db.execute("UPDATE event SET detail=json_set(COALESCE(detail,'{}'),'$.rvfi_anchor_cycle',?) "
                           "WHERE id=? AND run_id=?", (cyc, eid, rid))
            back = args.window
            if cls == 'hang':     # the last retirement is `since_ack` cycles back
                aux = db.execute('SELECT aux FROM event WHERE id=?', (eid,)).fetchone()[0] or ''
                ms = re.search(r'since_ack=(\d+)', aux)
                back += int(ms.group(1)) if ms else 2000
            for base_hart, p in files:
                rows = rvfi_read(p, max(0, cyc - back), cyc + args.window // 4, 400, base_hart // nh,
                                 anchor=cyc)
                db.executemany('INSERT INTO rvfi VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
                               [(rid, eid) + r for r in rows])
                n_rv += len(rows)
    # sampled PC profile
    n_pc = 0
    if files and args.profile_step and run.max_cycle > 4 * args.profile_step:
        for base_hart, p in files:
            c = 0
            while c < run.max_cycle:
                for r in rvfi_read(p, c, c + 4000, 48, base_hart // max(1, len(harts))):
                    db.execute('INSERT INTO pc_sample VALUES(?,?,?,?,?,?,?)',
                               (rid, r[0], r[1], r[2], r[3], r[4], pc_region(int(r[4], 16))))
                    n_pc += 1
                c += args.profile_step
    if n_pc == 0:
        for seq, cyc, exact, core, hart, cls, etype, addr, pc, aux, detail, raw in run.rows:
            if etype != 'progress.cycprog' or not pc:
                continue
            region = pc_region(int(pc, 16))
            priv = 3 if region in ('rom', 'low', 'firmware', 'payload-phys') else (
                1 if region in ('kernel', 'kernel-vm') else 0 if region == 'user' else None)
            db.execute('INSERT INTO pc_sample VALUES(?,?,?,?,?,?,?)',
                       (rid, cyc, core, hart, priv, pc, region))
            n_pc += 1
    db.commit()
    print(f'  + {tag}/{test}: {len(run.rows)} events, {len(run.census)} census, {len(run.uart)} uart, '
          f'{n_rv} rvfi, {n_pc} pc samples, last_cycle={run.max_cycle}, verdict={run.verdict} '
          f'[{time.time() - t0:.0f}s]', flush=True)


def load_symbols(db, elf):
    p = Path(elf)
    image = p.name
    for part in p.parts:
        if part.startswith('build-'):
            image = f'{part}/{p.name}'
    if db.execute('SELECT 1 FROM symbol WHERE image=? LIMIT 1', (image,)).fetchone():
        return
    nm = sorted(glob.glob('/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-*/bin/riscv-none-elf-nm'))
    if not nm or not p.is_file():
        return
    out = subprocess.run([nm[-1], '-n', '-S', '--defined-only', str(p)], capture_output=True, text=True).stdout
    rows = []
    for ln in out.splitlines():
        f = ln.split()
        if len(f) == 4 and f[2] in 'tTwW':
            rows.append((image, int(f[0], 16), int(f[1], 16), f[3]))
        elif len(f) == 3 and f[1] in 'tTwW':
            rows.append((image, int(f[0], 16), 0, f[2]))
    db.executemany('INSERT INTO symbol VALUES(?,?,?,?)', rows)
    db.commit()
    print(f'  symbols: {len(rows)} from {image}')


def verified_media_export(directory, state):
    """Only a matching worker receipt and intact flash image qualify a held export."""
    try:
        receipt = json.loads((directory / 'media.json').read_text())
        if (receipt['format'] != 'g6lc-storamic-flash-hex64-v1'
                or not receipt['source_snapshot'] or receipt['generation'] <= 0
                or not receipt['model_sha256'] or receipt['flash'] <= 0 or receipt['flash'] % 8
                or any(receipt[k] != state[k] for k in
                       ('generation', 'source_snapshot', 'source_cycle', 'model_sha256', 'firmware_sha256'))):
            return False
        image = directory / 'media.hex'
        if image.stat().st_size != receipt['flash'] // 8 * 17:
            return False
        digest = hashlib.sha256()
        with image.open('rb') as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(chunk)
        return digest.hexdigest() == receipt['sha256']
    except (OSError, ValueError, KeyError, TypeError):
        return False


def discover(root, tag):
    """(test, kind, log, meta) for every model log of a run directory."""
    # Snapshot runs live directly at `<root>/hyp8-snapshots/<snap_tag>/run.log`
    # (or `<root>/<tag>/run.log` when `tag` already starts with `hyp8-snapshots/`).
    for snap_dir in (root / tag, root / 'hyp8-snapshots' / tag):
        snap_log = snap_dir / 'run.log'
        if snap_log.is_file() and ((snap_dir / 'state.json').is_file() or
                                   (snap_dir / 'worker.py').is_file()):
            st_meta = {}
            if (snap_dir / 'state.json').is_file():
                try:
                    st_meta = json.loads((snap_dir / 'state.json').read_text())
                except ValueError:
                    st_meta = {}
            ck_meta = {}
            if (snap_dir / 'checkpoint.json').is_file():
                try:
                    ck_meta = json.loads((snap_dir / 'checkpoint.json').read_text())
                except ValueError:
                    ck_meta = {}
            ident = st_meta.get('identity') or ck_meta.get('identity') or {}
            snap_cycle = ck_meta.get('cycle') or st_meta.get('cycle') or st_meta.get('restored_cycle')
            test_name = 'resume' if st_meta.get('restored_cycle') is not None else 'snapshot'
            meta = {
                'modelSha256': ident.get('model_sha256') or st_meta.get('model_sha256'),
                'elf': ident.get('firmware'),
                'argv': ident.get('flags'),
                'budget': ident.get('cap') or st_meta.get('cap') or 0,
                'snap_state': st_meta.get('state'),
                'snap_error': st_meta.get('error'),
                'snap_cycle': snap_cycle,
                'export_verified': (st_meta.get('state') == 'exported'
                                    and verified_media_export(snap_dir, st_meta)),
            }
            return snap_dir, [(test_name, 'snapshot', snap_log, meta)]
    out = root / tag / 'output'
    found = []
    wit = out / 'run-hyp8.log'
    if wit.is_file():
        meta = {}
        if (out / 'witness.json').is_file():
            meta = json.loads((out / 'witness.json').read_text())
            # The firmware runner writes maxCycles/firmware; probe wrappers use budget/elf.
            meta.setdefault('budget', meta.get('maxCycles'))
            meta.setdefault('elf', meta.get('firmware'))
        found.append(('boot', 'witness', wit, meta))
        return out, found
    # mc-directed-results.json is written after every test; its
    # smokes-results.json mirror only when the suite ends, so a stopped or
    # still-running suite is discovered through the former.
    seen = set()
    res = {}
    for name, kind in (('smokes-results.json', 'smoke'), ('mc-directed-results.json', 'smoke'),
                       ('probe-results.json', 'probe')):
        if (out / name).is_file():
            res = json.loads((out / name).read_text())
            for test, e in res.get('tests', {}).items():
                log = out / f'{test}.log'
                gcc_log = out / f'{test}.gcc.log'
                meta = {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                        'argv': e.get('argv'), 'elf': (e.get('argv') or [None])[-1],
                        'state': e.get('state'), 'oracle': e.get('oracle'),
                        'test_kind': e.get('kind')}
                if log.is_file() and test not in seen:
                    seen.add(test)
                    found.append((test, kind, log, meta))
                elif e.get('state') == 'build_fail' and gcc_log.is_file() and test not in seen:
                    seen.add(test)
                    found.append((test, 'build_fail', gcc_log, meta))
    # Native Storamic checkpoint directed runs use `cases` rather than the
    # smoke/probe `tests` schema. Preserve their runner verdict (`why`) as
    # metadata; the model log parser independently extracts checkpoint state
    # transitions, preload evidence, assertions and retirement progress.
    sto_res = out / 'storamic-ckpt-results.json'
    if sto_res.is_file():
        res = json.loads(sto_res.read_text())
        for test, e in res.get('cases', {}).items():
            if test.startswith('_') or not isinstance(e, dict):
                continue
            log = out / e.get('log', f'{test}.log')
            meta = {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                    'elf': str(out / 'elf' / f'{test}.elf'), 'state': 'timeout' if e.get('timed_out') else 'done',
                    'ckpt_pass': e.get('pass'), 'ckpt_why': e.get('why'),
                    'ckpt_state': e.get('state'), 'prog_exit': e.get('prog_exit')}
            if log.is_file() and test not in seen:
                seen.add(test)
                found.append((test, 'smoke', log, meta))
        for item in res.get('incomplete', []):
            test = str(item).split(':', 1)[0]
            gcc_log = out / f'{test}.gcc.log'
            meta = {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                    'state': 'build_fail', 'ckpt_pass': False, 'ckpt_why': str(item)}
            if gcc_log.is_file() and test not in seen:
                seen.add(test)
                found.append((test, 'build_fail', gcc_log, meta))
    # IPC smokes use prebuilt ELFs from the integration directory, not
    # output/elf. Older and interrupted suites can lack the final receipt.
    ipc_file = out / 'ipc_suite_results.json'
    ipc = json.loads(ipc_file.read_text()) if ipc_file.is_file() else {}
    for log in sorted(out.glob('smoke_*.log')):
        if log.stem in seen or log.name.endswith('.gcc.log') or not log.is_file() or not log.stat().st_size:
            continue
        seen.add(log.stem)
        found.append((log.stem, 'smoke', log, {'intTag': ipc.get('tag')}))
    # Keep instrumented PGO executions separate from final-model tests.
    for log in sorted((out / 'model/pgo-train').glob('train*.log')):
        if re.fullmatch(r'train\d+', log.stem) and log.is_file() and log.stat().st_size:
            found.append(('pgo-' + log.stem, 'training', log, {'intTag': tag}))
    # A test in flight when its runner died has a model log and no entry.
    if (out / 'elf').is_dir():
        for elf in sorted((out / 'elf').glob('*.elf')):
            log = out / f'{elf.stem}.log'
            if elf.stem not in seen and log.is_file() and log.stat().st_size:
                seen.add(elf.stem)
                found.append((elf.stem, 'smoke', log,
                              {'intTag': res.get('intTag') or ipc.get('tag'), 'modelSha256': res.get('modelSha256'),
                               'elf': str(elf), 'state': 'in-flight'}))
    return out, found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--db', default=os.environ.get('HYP8_TRACEDB', 'hyp8-trace.sqlite'))
    ap.add_argument('--runs-root', default='/opt/testharness/runs')
    ap.add_argument('--window', type=int, default=int(os.environ.get('HYP8_TRACE_WINDOW', '300')),
                    help='RVFI cycles kept before an anchor (a quarter of it after)')
    ap.add_argument('--anchors', type=int, default=6,
                    help='first N events of each error type get RVFI context')
    ap.add_argument('--profile-step', type=int, default=5000000)
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--rvfi-offset', metavar='CORE:DELTA', type=rvfi_offset, action='append', default=[],
                    help='RVFI stamp minus local cycle for this physical core; use unscoped:N for known legacy events only; repeat per core')
    ap.add_argument('tags', nargs='*', default=os.environ.get('HYP8_TRACE_RUNS', '').split())
    args = ap.parse_args()
    args.rvfi_offsets = dict(args.rvfi_offset)
    if len(args.rvfi_offsets) != len(args.rvfi_offset):
        ap.error('duplicate RVFI offset for a core')
    root = Path(args.runs_root).resolve()
    Path(args.db).parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(args.db)
    db.executescript(SCHEMA)
    db.execute('DELETE FROM etype')
    db.executemany('INSERT INTO etype VALUES(?,?,?,?,?)',
                   [(k, k.split('.')[0], v[0], v[1], v[2]) for k, v in ETYPES.items()])
    tags = []
    for t in args.tags:
        if Path(t).is_absolute():
            try:
                t = Path(t).relative_to(root).as_posix()
            except ValueError:
                ap.error(f'absolute run path must be under --runs-root: {t}')
        if any(c in t for c in '*?['):
            tags += sorted(str(p.relative_to(root)).replace('\\', '/') for p in root.glob(t))
        else:
            tags.append(t)
    if args.rvfi_offsets and len(tags) != 1:
        ap.error('calibrate one run tag at a time')
    for tag in tags:
        out, found = discover(root, tag)
        if not found:
            print(f'  ! {tag}: no model log')
            continue
        for test, kind, log, meta in found:
            ingest_run(db, tag, test, kind, log, out, meta, args)
            if meta.get('elf') and kind in ('witness', 'snapshot'):
                load_symbols(db, meta['elf'])
    # register every observed error type under its longest known prefix
    for (e,) in db.execute('SELECT DISTINCT etype FROM event').fetchall():
        k = etype_of(e)
        if k and not db.execute('SELECT 1 FROM etype WHERE etype=?', (e,)).fetchone():
            v = ETYPES[k]
            db.execute('INSERT OR IGNORE INTO etype VALUES(?,?,?,?,?)', (e, e.split('.')[0], v[0], v[1], v[2]))
    # Existing unchanged runs do not need their large logs reparsed just to gain
    # the derived taxonomy; backfill it once from the already ingested rows.
    analyze_events(db, only_missing=True)
    db.commit()
    db.close()
    th_out = os.environ.get('TH_OUT_DIR')
    if th_out and Path(th_out).resolve() != Path(args.db).parent.resolve():
        shutil.copy2(args.db, Path(th_out) / Path(args.db).name)
    print('db:', args.db, os.path.getsize(args.db), 'bytes')
    return 0


if __name__ == '__main__':
    sys.exit(main())

#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""hyp8 boot-witness automation: milestone watch, milestone-triggered stop,
and periodic tracedb ingest for long-running OpenWrt boot witnesses.

This is the promoted, configuration-driven consolidation of the ad-hoc
bootwatch_active.py / autostop-diag.py / auto-ingest-active.sh daemons that
previously lived in the testharness /tmp and were patched in place by dozens
of one-off scripts. All run-specific knowledge now lives in a JSON config:
the tag list, the milestone regexes, and the per-tag stop patterns.

Usage (typically on the testharness host, see run_bootwatch.sh):
  bootwatch.py --config specs.json watch      # milestone log daemon
  bootwatch.py --config specs.json autostop   # stop+ingest on milestone/panic
  bootwatch.py --config specs.json ingest     # periodic re-ingest loop
  bootwatch.py --config specs.json once       # one-shot scan, then exit

Config schema:
  {
    "tags": ["hyp8-bootwitness-...", ...],
    "stop_specs": {"<tag>": "regex", ...},     # optional per-tag stop regex
    "milestone_regex": "...",                   # optional override
    "ingest_db": "/opt/testharness/tracedb/hyp8-trace.sqlite",
    "ingest_script": "/opt/testharness/tracedb/ingest.py",
    "log": "/opt/testharness/runs/bootwatch.log",
    "period_seconds": 180,
    "ingest_every_loops": 1,
    "max_loops": 0                              # 0 = forever
  }
"""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
import traceback

RUNS = Path('/opt/testharness/runs')

DEFAULT_MILESTONE = (
    r'(Memory:|SLUB:|clocksource|Switched to clocksource|initcall|initramfs'
    r'|Freeing unused|Run /init|as init process|/bin/sh|Console is alive'
    r'|procd|press Enter|can.t access tty|random: crng|Kernel panic|Oops'
    r'|BUG:|%Error|assert|virtio|eth0|NETPROBE|NETWIT)'
)
PANIC_RE = re.compile(r'Kernel panic|Oops|BUG:', re.I)


def load_config(path):
    cfg = json.loads(Path(path).read_text())
    cfg.setdefault('ingest_db', '/opt/testharness/tracedb/hyp8-trace.sqlite')
    cfg.setdefault('ingest_script', '/opt/testharness/tracedb/ingest.py')
    cfg.setdefault('log', str(RUNS / 'bootwatch.log'))
    cfg.setdefault('period_seconds', 180)
    cfg.setdefault('ingest_every_loops', 1)
    cfg.setdefault('max_loops', 0)
    cfg.setdefault('stop_specs', {})
    cfg.setdefault('milestone_regex', DEFAULT_MILESTONE)
    return cfg


def scan(tag, key_re):
    """Return (cycle, new_milestone_lines) for one witness tag."""
    out = RUNS / tag / 'output'
    cyc = 0
    lines = []
    lp = out / 'run-hyp8.log'
    if lp.is_file():
        tail = lp.read_text(errors='replace').splitlines()[-800:]
        for ln in reversed(tail):
            m = re.search(r'\bcyc=(\d+)', ln)
            if m:
                cyc = int(m.group(1))
                break
    hits = []
    up = out / 'uart.txt'
    if not up.is_file():
        up = lp
    if up.is_file():
        for ln in up.read_text(errors='replace').splitlines():
            if key_re.search(ln):
                hits.append(ln)
    return cyc, hits


def ingest(cfg, tag):
    try:
        subprocess.run(
            ['python3', cfg['ingest_script'], '--db', cfg['ingest_db'],
             '--force', tag],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180)
    except Exception:
        pass


def stop_witness(tag):
    try:
        w = json.load(open(RUNS / tag / 'output' / 'witness.json'))
        pid = int(w.get('pid', 0))
        if pid:
            os.kill(pid, signal.SIGTERM)
            return pid
    except Exception:
        return 0
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--config', required=True)
    ap.add_argument('mode', choices=['watch', 'autostop', 'ingest', 'once'])
    args = ap.parse_args()
    cfg = load_config(args.config)
    tags = cfg['tags']
    key_re = re.compile(cfg['milestone_regex'], re.I)
    stop_specs = {t: re.compile(p, re.I | re.M)
                  for t, p in cfg['stop_specs'].items()}

    out = open(cfg['log'], 'a', buffering=1)

    def log(*parts):
        print(time.strftime('%F %T'), *parts, file=out)

    log('BOOTWATCH_START', args.mode, f'{len(tags)} tags')
    seen = {}
    last_bucket = {}
    stopped = set()
    loops = 0
    while True:
        loops += 1
        try:
            # Tag entries may be glob patterns (e.g. hyp8-netwitness-netbootw*):
            # expand them against the runs directory each loop so witness
            # iterations do not require a spec redeploy. stop_specs keys are
            # matched with the same globbing, first hit wins.
            import fnmatch
            concrete = []
            for t in tags:
                if '*' in t or '?' in t:
                    concrete.extend(sorted(
                        p.name for p in RUNS.glob(t) if p.is_dir()))
                else:
                    concrete.append(t)

            def spec_for(tag):
                if tag in stop_specs:
                    return stop_specs[tag]
                for k, v in cfg['stop_specs'].items():
                    if ('*' in k or '?' in k) and fnmatch.fnmatch(tag, k):
                        return re.compile(v, re.I | re.M)
                return None

            for tag in concrete:
                seen.setdefault(tag, set())
                last_bucket.setdefault(tag, 0)
                cyc, hits = scan(tag, key_re)
                for ln in hits:
                    if ln not in seen[tag]:
                        seen[tag].add(ln)
                        log(tag, 'MILESTONE', f'cyc={cyc}', ln[:200])
                if cyc // 10000000 > last_bucket[tag]:
                    last_bucket[tag] = cyc // 10000000
                    log(tag, 'CYC', cyc)
                if args.mode in ('autostop', 'once') and spec_for(tag) is not None \
                        and tag not in stopped:
                    up = RUNS / tag / 'output' / 'uart.txt'
                    if not up.is_file():
                        # Some integration models never write uart.txt; the
                        # UART byte stream is cycle-attributed inside the
                        # model log instead. Fall back to it rather than
                        # staying blind for the whole run.
                        up = RUNS / tag / 'output' / 'run-hyp8.log'
                    if up.is_file():
                        text = up.read_text(errors='replace')[-200000:]
                        m = spec_for(tag).search(text)
                        panic = PANIC_RE.search(text)
                        if m or panic:
                            log(tag, 'MATCH',
                                repr((m or panic).group(0))[:120])
                            ingest(cfg, tag)
                            pid = stop_witness(tag)
                            log(tag, 'STOPPED', pid)
                            stopped.add(tag)
            if args.mode == 'ingest' or (
                    args.mode in ('watch', 'autostop')
                    and loops % max(1, cfg['ingest_every_loops']) == 0):
                if args.mode == 'ingest':
                    for tag in concrete:
                        ingest(cfg, tag)
        except Exception:
            traceback.print_exc(file=out)
        if args.mode == 'once':
            break
        if stop_specs and concrete and all(
                tag in stopped or spec_for(tag) is None for tag in concrete):
            log('BOOTWATCH_ALL_STOPPED')
            break
        if cfg['max_loops'] and loops >= cfg['max_loops']:
            log('BOOTWATCH_MAX_LOOPS')
            break
        time.sleep(cfg['period_seconds'])
    out.close()


if __name__ == '__main__':
    main()

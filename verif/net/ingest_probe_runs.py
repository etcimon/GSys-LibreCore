#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Ingest hyp8 probe-run logs into a sqlite evidence db for pattern analysis.

Scans run-hyp8.log files, reconstructs the guest UART stream, correlates byte
positions to core cycles via [cycprog] records, and extracts structured records:
boot events, initcall timings, oops/panic signatures, and verdict markers.

Usage:
  ingest_probe_runs.py DBPATH RUNDIR [RUNDIR...]   # ingest
  ingest_probe_runs.py DBPATH --query NAME         # canned pattern query

Canned queries: crashes, initcalls, bootcost, markers, runs
"""
import json
import re
import sqlite3
import sys
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS run(
  tag TEXT PRIMARY KEY, path TEXT, bytes INTEGER, cycles INTEGER, ingested TEXT);
CREATE TABLE IF NOT EXISTS uart_index(
  tag TEXT, char_idx INTEGER, cycle INTEGER, PRIMARY KEY(tag,char_idx));
CREATE TABLE IF NOT EXISTS boot_event(
  tag TEXT, kind TEXT, char_idx INTEGER, cycle INTEGER, guest_us INTEGER, detail TEXT);
CREATE TABLE IF NOT EXISTS initcall(
  tag TEXT, boot INTEGER, name TEXT, retval TEXT, usecs INTEGER,
  char_idx INTEGER, cycle INTEGER);
CREATE TABLE IF NOT EXISTS crash(
  tag TEXT, boot INTEGER, epc TEXT, ra TEXT, badaddr TEXT, cause TEXT,
  guest_us INTEGER, char_idx INTEGER, cycle INTEGER, callchain TEXT);
CREATE TABLE IF NOT EXISTS marker(
  tag TEXT, name TEXT, value TEXT, char_idx INTEGER, cycle INTEGER);
"""

UART_RE = re.compile(rb".?\[uart\] (.)", re.S)
UART_NL_RE = re.compile(rb".?\[uart\] $")
CYCPROG_RE = re.compile(rb"\[cycprog\].*?cyc=(\d+)")
BOOT_BANNER = "OpenSBI v1.5"


def load_run(path):
    data = path.read_bytes().replace(b"\r", b"")
    chars = []
    cycprog = []
    pos = 0
    for line in data.split(b"\n"):
        m = UART_RE.match(line)
        if m:
            chars.append((pos, m.group(1)))
        elif UART_NL_RE.match(line):
            chars.append((pos, b"\n"))
        cm = CYCPROG_RE.search(line)
        if cm:
            cycprog.append((pos, int(cm.group(1))))
        pos += len(line) + 1
    return chars, cycprog


def cycle_at(cycprog, byte_pos):
    # nearest cycprog sample at or before the byte position
    best = None
    for pos, cyc in cycprog:
        if pos <= byte_pos:
            best = cyc
        else:
            break
    return best


def ingest(db, tag, path):
    chars, cycprog = load_run(path)
    if not chars:
        return 0
    stream = b"".join(c for _, c in chars).decode("ascii", "replace")
    byte_pos = [p for p, _ in chars]

    def cyc_of(idx):
        if idx >= len(byte_pos):
            idx = len(byte_pos) - 1
        return cycle_at(cycprog, byte_pos[idx])

    maxcyc = cycprog[-1][1] if cycprog else None
    db.execute("INSERT OR REPLACE INTO run VALUES(?,?,?,?,datetime('now'))",
               (tag, str(path), path.stat().st_size, maxcyc))
    db.execute("DELETE FROM boot_event WHERE tag=?", (tag,))
    db.execute("DELETE FROM initcall WHERE tag=?", (tag,))
    db.execute("DELETE FROM crash WHERE tag=?", (tag,))
    db.execute("DELETE FROM marker WHERE tag=?", (tag,))

    # boot segmentation by OpenSBI banner
    banners = [m.start() for m in re.finditer(re.escape(BOOT_BANNER), stream)] or [0]

    def boot_of(idx):
        b = 0
        for i, start in enumerate(banners):
            if idx >= start:
                b = i
        return b

    def guest_us(idx):
        # nearest preceding kernel timestamp [    x.yyyyyy]
        window = stream[max(0, idx - 400):idx]
        ts = re.findall(r"\[\s*(\d+)\.(\d{6})\]", window)
        if not ts:
            return None
        s, us = ts[-1]
        return int(s) * 1000000 + int(us)

    for m in re.finditer(re.escape(BOOT_BANNER), stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "opensbi_banner", m.start(), cyc_of(m.start()), None, None))
    for m in re.finditer(r"Linux version \S+", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "linux_version", m.start(), cyc_of(m.start()), None, m.group(0)))
    for m in re.finditer(r"Run /init as init process", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "userspace", m.start(), cyc_of(m.start()), guest_us(m.start()), None))
    for m in re.finditer(r"initcall (\S+?) returned (\S+) after (\d+) usecs", stream):
        db.execute("INSERT INTO initcall VALUES(?,?,?,?,?,?,?)",
                   (tag, boot_of(m.start()), m.group(1), m.group(2), int(m.group(3)),
                    m.start(), cyc_of(m.start())))
    # oops / panic signatures
    for m in re.finditer(r"Unable to handle kernel (\S+.*?)\n", stream):
        pass
    oops_iter = list(re.finditer(r"epc\s*:\s*(\S+).*?ra\s*:\s*(\S+)", stream, re.S))
    for m in re.finditer(r"Oops \[#(\d+)\]", stream):
        # capture the block following the oops up to end trace or 3000 chars
        block = stream[m.start():m.start() + 3000]
        end = block.find("end trace")
        if end > 0:
            block = block[:end + 30]
        epc = re.search(r"epc : (\S+)", block)
        ra = re.search(r"ra : (\S+)", block)
        badaddr = re.search(r"at virtual address (\S+)", stream[max(0, m.start() - 300):m.start() + 100])
        cause = re.search(r"cause : (\S+)", block)
        chain = re.findall(r"(\w[\w_]+)\+0x[0-9a-f]+/0x[0-9a-f]+", block)
        db.execute("INSERT INTO crash VALUES(?,?,?,?,?,?,?,?,?,?)",
                   (tag, boot_of(m.start()),
                    epc.group(1) if epc else None, ra.group(1) if ra else None,
                    badaddr.group(1) if badaddr else None,
                    cause.group(1) if cause else None,
                    guest_us(m.start()), m.start(), cyc_of(m.start()),
                    json.dumps(chain[:12])))
    for m in re.finditer(r"Kernel panic[^\n]*", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "panic", m.start(), cyc_of(m.start()), guest_us(m.start()), m.group(0)[:120]))
    for m in re.finditer(r"(NETVAL_[A-Z0-9_]+|BOOTDIAG_[A-Z0-9_]+)\s+([^\r\n]+)", stream):
        db.execute("INSERT INTO marker VALUES(?,?,?,?,?)",
                   (tag, m.group(1), m.group(2)[:240], m.start(), cyc_of(m.start())))
    db.commit()
    return len(stream)


QUERIES = {
    "runs": "SELECT tag,cycles/1000000.0 AS mcyc,bytes/1024 AS kb FROM run ORDER BY tag",
    "crashes": """SELECT c.tag,c.boot,c.epc,c.badaddr,c.cause,c.guest_us,c.cycle/1000000.0,
                         substr(c.callchain,1,110)
                  FROM crash c ORDER BY c.tag,c.boot""",
    "initcalls": """SELECT name,count(*),avg(usecs),max(usecs) FROM initcall
                    GROUP BY name ORDER BY avg(usecs) DESC LIMIT 25""",
    "bootcost": """SELECT e.tag, e.boot,
                          (SELECT cycle FROM boot_event l WHERE l.tag=e.tag AND l.kind='linux_version' LIMIT 1)/1000000.0 AS linux_mcyc,
                          e.cycle/1000000.0
                   FROM boot_event e WHERE e.kind='userspace' ORDER BY e.tag""",
    "markers": "SELECT tag,name,count(*) FROM marker GROUP BY tag,name ORDER BY tag,name",
    "perf": """SELECT tag,name,value,cycle/1000000.0 AS mcyc FROM marker
               WHERE name LIKE 'NETVAL_PERF_%' OR name LIKE 'NETVAL_MP_%' OR name='NETVAL_END'
               ORDER BY tag,char_idx""",
    "netval": """SELECT tag,
                        sum(CASE WHEN value LIKE 'PASS%' THEN 1 ELSE 0 END) AS pass_cnt,
                        sum(CASE WHEN value LIKE 'FAIL%' THEN 1 ELSE 0 END) AS fail_cnt,
                        max(cycle)/1000000.0 AS last_mcyc
                 FROM marker WHERE name LIKE 'NETVAL_%' AND name NOT IN ('NETVAL_BEGIN','NETVAL_END')
                 GROUP BY tag ORDER BY tag""",
}


def main(argv):
    db = sqlite3.connect(argv[1])
    db.executescript(SCHEMA)
    if len(argv) > 2 and argv[2] == "--query":
        for row in db.execute(QUERIES[argv[3]]):
            print(" | ".join("null" if v is None else str(v) for v in row))
        return 0
    for arg in argv[2:]:
        p = Path(arg)
        if p.is_dir():
            p = p / "output" / "run-hyp8.log"
        if not p.exists():
            print("skip missing", arg, file=sys.stderr)
            continue
        tag = p.parent.parent.name if p.parent.name == "output" else p.parent.name
        n = ingest(db, tag, p)
        print("ingested", tag, n, "uart chars")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

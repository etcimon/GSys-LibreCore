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

Canned queries: crashes, initcalls, bootcost, markers, events, perf, netval, runs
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
CREATE INDEX IF NOT EXISTS idx_run_cycles ON run(cycles DESC);
CREATE INDEX IF NOT EXISTS idx_boot_event_tag_kind ON boot_event(tag, kind, char_idx);
CREATE INDEX IF NOT EXISTS idx_initcall_tag_usecs ON initcall(tag, usecs DESC);
CREATE INDEX IF NOT EXISTS idx_initcall_name ON initcall(name);
CREATE INDEX IF NOT EXISTS idx_crash_tag_cycle ON crash(tag, cycle DESC);
CREATE INDEX IF NOT EXISTS idx_marker_tag_name ON marker(tag, name, char_idx);
"""

UART_RE = re.compile(rb".?\[uart\] (.)", re.S)
UART_NL_RE = re.compile(rb".?\[uart\] $")
CYCPROG_RE = re.compile(rb"\[cycprog\].*?cyc=(\d+)")
BOOT_BANNER = "OpenSBI v1.5"
MARKER_RE = re.compile(
    r"(NETVAL_[A-Z0-9_]+|NETWIT_[A-Z0-9_]+|BOOTDIAG_[A-Z0-9_]+|NET4P_[A-Z0-9_]+|NETPROBE_[A-Z0-9_]+)"
    r"(?:(?:[ \t]+|=)([^\r\n]+))?"
)


def load_run(path):
    raw = path.read_bytes().replace(b"\r", b"")
    data = raw.split(b"\x00", 1)[0]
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


def clean_tok(tok):
    if not tok:
        return None
    tok = re.split(r"\[|Oops|epc", tok, maxsplit=1)[0].strip()
    return tok or None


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
    for tbl in ("uart_index", "boot_event", "initcall", "crash", "marker"):
        db.execute(f"DELETE FROM {tbl} WHERE tag=?", (tag,))

    # Periodic UART-to-cycle index for SQL correlation
    for i in range(0, len(stream), 256):
        db.execute("INSERT OR REPLACE INTO uart_index VALUES(?,?,?)", (tag, i, cyc_of(i)))
    if len(stream) > 0:
        db.execute("INSERT OR REPLACE INTO uart_index VALUES(?,?,?)",
                   (tag, len(stream) - 1, cyc_of(len(stream) - 1)))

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
    for m in re.finditer(r"Memory: [^\r\n]+available[^\r\n]*", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "memory_map", m.start(), cyc_of(m.start()), guest_us(m.start()), m.group(0)[:120]))
    for m in re.finditer(r"INITRD: [^\r\n]*overlaps in-use memory region[^\r\n]*", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "initrd_overlap", m.start(), cyc_of(m.start()), guest_us(m.start()), m.group(0)[:120]))
    for m in re.finditer(r"clocksource: Switched to clocksource (\S+)", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "clocksource", m.start(), cyc_of(m.start()), guest_us(m.start()), m.group(1)))
    for m in re.finditer(r"probe of (\S+\.virtio_mmio) returned (\S+) after (\d+) usecs", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "virtio_mmio_probe", m.start(), cyc_of(m.start()), guest_us(m.start()),
                    f"{m.group(1)} rc={m.group(2)} {m.group(3)}us"))
    for m in re.finditer(r"Unpacking initramfs\.\.\.", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "unpack_initramfs", m.start(), cyc_of(m.start()), guest_us(m.start()), None))
    for m in re.finditer(r"Run /init as init process", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "userspace", m.start(), cyc_of(m.start()), guest_us(m.start()), None))
    for m in re.finditer(r"initcall (\S+?) returned (\S+) after (\d+) usecs", stream):
        db.execute("INSERT INTO initcall VALUES(?,?,?,?,?,?,?)",
                   (tag, boot_of(m.start()), m.group(1), m.group(2), int(m.group(3)),
                    m.start(), cyc_of(m.start())))
    for m in re.finditer(r"Oops \[#(\d+)\]", stream):
        pre = stream[max(0, m.start() - 350):m.start() + 120]
        block = stream[m.start():m.start() + 3000]
        end = block.find("end trace")
        if end > 0:
            block = block[:end + 30]
        epc = re.search(r"epc\s*:\s*(\S+)", block)
        ra = re.search(r"ra\s*:\s*(\S+)", block)
        badaddr = re.search(r"at virtual address\s+([0-9a-fA-F]+)", pre)
        cause = re.search(r"cause\s*:\s*([0-9a-fA-Fx]+)", block)
        if not cause:
            cause = re.search(r"Unable to handle kernel ([^\r\n\[]+)", pre)
        chain = re.findall(r"(\w[\w_]+)\+0x[0-9a-f]+/0x[0-9a-f]+", block)
        db.execute("INSERT INTO crash VALUES(?,?,?,?,?,?,?,?,?,?)",
                   (tag, boot_of(m.start()),
                    clean_tok(epc.group(1)) if epc else None,
                    clean_tok(ra.group(1)) if ra else None,
                    badaddr.group(1) if badaddr else None,
                    cause.group(1).strip()[:80] if cause else None,
                    guest_us(m.start()), m.start(), cyc_of(m.start()),
                    json.dumps(chain[:12])))
    for m in re.finditer(r"Kernel panic[^\n]*", stream):
        db.execute("INSERT INTO boot_event VALUES(?,?,?,?,?,?)",
                   (tag, "panic", m.start(), cyc_of(m.start()), guest_us(m.start()), m.group(0)[:120]))
    for m in MARKER_RE.finditer(stream):
        db.execute("INSERT INTO marker VALUES(?,?,?,?,?)",
                   (tag, m.group(1), (m.group(2) or "")[:240], m.start(), cyc_of(m.start())))
    db.commit()
    return len(stream)


QUERIES = {
    "runs": "SELECT tag,round(cycles/1000000.0,2) AS mcyc,bytes/1024 AS kb FROM run ORDER BY cycles DESC LIMIT 30",
    "crashes": """SELECT c.tag,c.boot,c.epc,c.badaddr,c.cause,c.guest_us,round(c.cycle/1000000.0,2),
                         substr(c.callchain,1,110)
                  FROM crash c ORDER BY c.cycle DESC""",
    "initcalls": """SELECT name,count(*),round(avg(usecs),1),max(usecs) FROM initcall
                    GROUP BY name ORDER BY avg(usecs) DESC LIMIT 25""",
    "bootcost": """SELECT e.tag,
                          round((SELECT cycle FROM boot_event l WHERE l.tag=e.tag AND l.kind='linux_version' LIMIT 1)/1000000.0,2) AS linux_mcyc,
                          round(e.cycle/1000000.0,2) AS user_mcyc
                   FROM boot_event e WHERE e.kind='userspace' ORDER BY e.tag""",
    "events": """SELECT tag,kind,count(*),round(max(cycle)/1000000.0,2)
                 FROM boot_event GROUP BY tag,kind ORDER BY tag,kind""",
    "markers": "SELECT tag,name,count(*),min(value) FROM marker GROUP BY tag,name ORDER BY tag,name",
    "perf": """SELECT tag,name,value,round(cycle/1000000.0,2) AS mcyc FROM marker
               WHERE name LIKE 'NETVAL_PERF_%' OR name LIKE 'NETVAL_MP_%' OR name='NETVAL_END'
               ORDER BY tag,char_idx""",
    "netval": """SELECT tag,
                        sum(CASE WHEN value LIKE 'PASS%' THEN 1 ELSE 0 END) AS pass_cnt,
                        sum(CASE WHEN value LIKE 'FAIL%' THEN 1 ELSE 0 END) AS fail_cnt,
                        round(max(cycle)/1000000.0,2) AS last_mcyc
                 FROM marker WHERE name LIKE 'NETVAL_%' AND name NOT IN ('NETVAL_BEGIN','NETVAL_END')
                 GROUP BY tag ORDER BY tag""",
    "net4p": """SELECT tag,
                       sum(CASE WHEN value LIKE 'PASS%' THEN 1 ELSE 0 END) AS pass_cnt,
                       sum(CASE WHEN value LIKE 'FAIL%' THEN 1 ELSE 0 END) AS fail_cnt,
                       round(max(cycle)/1000000.0,2) AS last_mcyc
                FROM marker WHERE name LIKE 'NET4P_%' AND name NOT IN ('NET4P_BEGIN','NET4P_END')
                GROUP BY tag ORDER BY tag""",
}


def compare_runs(db, tag_a, tag_b):
    print(f"=== COMPARE {tag_a} vs {tag_b} ===")
    for tag in (tag_a, tag_b):
        row = db.execute(
            "SELECT round(cycles/1000000.0,2), bytes/1024, "
            "(SELECT count(*) FROM crash c WHERE c.tag=r.tag), "
            "(SELECT count(*) FROM marker m WHERE m.tag=r.tag) "
            "FROM run r WHERE r.tag=?", (tag,)
        ).fetchone()
        print("  RUN:", tag, row)
    print("  EVENTS:")
    for row in db.execute(
        "SELECT tag, kind, count(*), round(min(cycle)/1000000.0,2), round(max(cycle)/1000000.0,2) "
        "FROM boot_event WHERE tag IN (?,?) GROUP BY tag, kind ORDER BY kind, tag",
        (tag_a, tag_b),
    ):
        print("   ", " | ".join(str(v) for v in row))
    print("  MARKERS:")
    for row in db.execute(
        "SELECT tag, name, value, round(cycle/1000000.0,2) "
        "FROM marker WHERE tag IN (?,?) ORDER BY tag, char_idx LIMIT 40",
        (tag_a, tag_b),
    ):
        print("   ", " | ".join(str(v) for v in row))


def main(argv):
    db = sqlite3.connect(argv[1])
    db.executescript(SCHEMA)
    if len(argv) > 2 and argv[2] == "--query":
        for row in db.execute(QUERIES[argv[3]]):
            print(" | ".join("null" if v is None else str(v) for v in row))
        return 0
    if len(argv) > 4 and argv[2] == "--compare":
        compare_runs(db, argv[3], argv[4])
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

#!/usr/bin/env python3
"""Comprehensive tracedb evaluation + tid48/hang dump inspection."""
import json, sqlite3, sys

DB = "/opt/testharness/tracedb/hyp8-trace.sqlite"
db = sqlite3.connect(DB)

print("=== 1. DB OVERVIEW ===")
print("runs:", db.execute("SELECT COUNT(*) FROM run").fetchone()[0],
      "events:", db.execute("SELECT COUNT(*) FROM event").fetchone()[0],
      "census:", db.execute("SELECT COUNT(*) FROM census").fetchone()[0],
      "threads:", db.execute("SELECT COUNT(*) FROM thread").fetchone()[0])

print("\n=== 2. RECENT NON-PASS & WITNESS RUNS (id >= 550) ===")
for r in db.execute("""
    SELECT id, rev, tag, test, kind, verdict, last_cycle, cores, harts,
           ROUND(log_bytes/1048576.0, 1)
    FROM run
    WHERE id >= 550 AND (verdict != 'pass' OR kind = 'witness')
    ORDER BY id DESC LIMIT 35
"""):
    print(r)

print("\n=== 3. EVENT CLASSES IN RECENT WITNESS / FAIL RUNS ===")
recent_ids = [r[0] for r in db.execute(
    "SELECT id FROM run WHERE id >= 625 AND (verdict != 'pass' OR kind = 'witness') ORDER BY id DESC LIMIT 12")]
ph = ",".join("?" * len(recent_ids))
for r in db.execute(f"""
    SELECT r.id, r.tag, r.test, e.class, e.etype, COUNT(*), MIN(e.cycle), MAX(e.cycle)
    FROM event e JOIN run r ON r.id = e.run_id
    WHERE r.id IN ({ph}) AND e.class NOT IN ('tlb', 'progress')
    GROUP BY r.id, e.class, e.etype
    ORDER BY r.id DESC, COUNT(*) DESC
""", recent_ids):
    print(r)

print("\n=== 4. HANGS IN RECENT WITNESS RUNS (655, 654, 653, 642, 645, 629) ===")
for r in db.execute("""
    SELECT r.id, r.tag, e.etype, e.core, e.hart, e.pc, e.addr, COUNT(*),
           MIN(e.cycle), MAX(e.cycle), e.aux
    FROM event e JOIN run r ON r.id = e.run_id
    WHERE r.id IN (655, 654, 653, 642, 645, 629) AND e.class = 'hang'
    GROUP BY r.id, e.etype, e.core, e.pc
    ORDER BY r.id DESC, MIN(e.cycle)
"""):
    print(r)

print("\n=== 5. ASSERTS IN RECENT RUNS (id >= 550) ===")
for r in db.execute("""
    SELECT r.id, r.tag, r.test, e.cycle, e.core, e.etype, e.aux, substr(e.raw, 1, 140)
    FROM event e JOIN run r ON r.id = e.run_id
    WHERE r.id >= 550 AND e.class = 'assert'
    ORDER BY r.id DESC, e.cycle LIMIT 20
"""):
    print(r)

print("\n=== 6. THREADS FOR 655, 654, 653, 642, 641, 635 ===")
for r in db.execute("""
    SELECT r.id, r.tag, r.test, t.core, t.hart, t.retired, t.ipc, t.last_cycle, t.max_gap, t.wfi
    FROM thread t JOIN run r ON r.id = t.run_id
    WHERE r.id IN (655, 654, 653, 642, 641, 635)
    ORDER BY r.id DESC, t.core, t.hart
"""):
    print(r)

# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from g6lc_hotpath_ingest import digest, ingest
from g6lc_sentinel_execution import carry_walkback, region_ranking, shortlist


class ExecutionTest(unittest.TestCase):
    def test_carry_screen_separates_static_sites_from_sampled_period(self):
        with closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                ATTACH ':memory:' AS host;
                CREATE TABLE host.functions(addr, name, size);
                INSERT INTO host.functions VALUES(1,'wide',90),(100,'small',10);
                CREATE TABLE host.insns(addr,func_addr,mnem,ops);
                INSERT INTO host.insns VALUES(1,1,'shrd','a'),(3,1,'shld','b'),(5,1,'adc','c'),
                    (7,1,'shrd','d'),(100,100,'shrd','a');
                CREATE TABLE sample(addr,func_addr,event,period);
                INSERT INTO sample VALUES(1,1,'cycles',7),(3,1,'cycles',8),(5,1,'cycles',18),
                    (100,100,'cycles',14),(100,100,'instructions',200);
            """)
            report = carry_walkback(db, "cycles", 100, 1)
            row, = report["word_transfer"]["ranked"]
            self.assertEqual(report["word_transfer"]["period"], 29)
            self.assertEqual((row["static_sites"], row["event_pct"], row["hottest"]["addr"]), (3, 15, 3))
            self.assertEqual(report["arithmetic_carry"]["period"], 18)

    def test_reviewed_ips_partition_shared_instructions(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            elf, dfg, bindings = root / "elf", root / "dfg", root / "bindings"
            elf.write_bytes(b"fixture")
            vertices = [dict(id=0, op="CONST", bits=8, inputs=[]),
                        dict(id=1, op="AND", bits=8, inputs=[[0, 0], [1, 0]])]
            vertices.extend(dict(id=i, op="REDOR", bits=1, inputs=[[0, 1]], file="x.sv", line=i)
                            for i in (2, 3))
            dfg.write_text(json.dumps(dict(schema="v3-sentinel-dfg-1", module="x",
                                           phase="post inline", vertices=vertices)))
            for ip in (9, 8):
                rows = [dict(vertex=i, symbol="leaf", snapshot_sha256=digest(dfg),
                             storage_epoch="pre-NBA", evidence="reviewed fixture",
                             native_ips=ips) for i, ips in [(2, [ip, 10]), (3, [10])]]
                bindings.write_text(json.dumps(dict(elf_sha256=digest(elf), bindings=rows)))
                with closing(sqlite3.connect(":memory:")) as db:
                    db.executescript("""
                        CREATE TABLE functions(addr INTEGER,name TEXT);
                        CREATE TABLE insns(addr INTEGER, func_addr INTEGER);
                        INSERT INTO functions VALUES(8,'leaf'),(9,'other');
                        INSERT INTO insns VALUES(8,8),(9,9),(10,8);
                    """)
                    if ip == 9:
                        with self.assertRaisesRegex(ValueError, "reviewed symbol"):
                            ingest(db, elf, [dfg], None, bindings)
                        continue
                    ingest(db, elf, [dfg], None, bindings)
                    db.executescript("""
                        INSERT INTO sample VALUES('cycles:u',8,8,7,1),('cycles:u',9,9,3,1),
                                                 ('cycles:u',10,8,20,1);
                    """)
                    report = region_ranking(db, "cycles:u", 30, 10)
                    self.assertEqual((report["unique_period"], report["unbound_period"],
                                      report["ambiguous_period"]), (7, 3, 20))
                    self.assertEqual(report["ranked"][0]["region"]["vertex"], 2)

    def test_time_walkback_conserves_coverage_and_ambiguous_parents(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            native, capture, elf = root / "native", root / "capture", root / "elf"
            elf.write_bytes(b"fixture")
            with closing(sqlite3.connect(native)) as db, db:
                db.executescript("""
                    CREATE TABLE functions(addr INTEGER, name TEXT, tier TEXT, size INTEGER);
                    INSERT INTO functions VALUES(1,'main','HOT',2),(3,'parent','HOT',2),
                                                (8,'leaf','HOT',4);
                    CREATE TABLE insns(addr INTEGER,func_addr INTEGER,mnem TEXT,ops TEXT);
                    INSERT INTO insns VALUES(8,8,'ret','');
                    CREATE TABLE calls(caller_addr INTEGER,target_addr INTEGER);
                    INSERT INTO calls VALUES(1,8),(1,8);
                    CREATE TABLE tail_jumps(caller_addr INTEGER,target_addr INTEGER);
                    INSERT INTO tail_jumps VALUES(3,8);
                """)
                ingest(db, elf, [], None, None)
            with closing(sqlite3.connect(capture)) as db, db, \
                    patch("g6lc_hotpath_ingest.subprocess.check_output",
                          side_effect=["Build ID: abc", "abc model", "8 t leaf\n8 t leaf_alias"]), \
                    patch("g6lc_hotpath_ingest.subprocess.Popen") as popen:
                db.execute("ATTACH DATABASE ? AS host", (str(native),))
                proc = popen.return_value.__enter__.return_value
                proc.stdout = [
                    "71.000000000: 20 cycles:u: 108 leaf+0x0 (model)",
                    "71.000000001: 15 cycles:u: 109 leaf+0x1 (model)",
                    "71.000000002: 40 cycles:u: 108 leaf_alias+0x0 (model)",
                    "71.000000003: 25 cycles:u: 108 leaf+0x0 (other)"]
                proc.wait.return_value = 0
                ingest(db, elf, [], root / "record", None, time_bins=2)
            args = native, capture, "cycles:u"
            report = shortlist(*args, groups={"lane": "leaf"})
            self.assertEqual(report["functions"][0]["entry_aliases"], ["leaf", "leaf_alias"])
            self.assertEqual(report["elapsed_window_periods"],
                             [{"lane": 20, "<unresolved>": 15}, {"lane": 40, "<other_dso>": 25}])
            parent, = report["static_parent_context"]
            self.assertEqual((parent["parent"], parent["child_self_pct"]), ("<multiple>", 60))
            with patch("g6lc_sentinel_execution.text_identity",
                       side_effect=[(8, 4, "same"), (9, 4, "same")]):
                with self.assertRaisesRegex(ValueError, "address or bytes differ"):
                    shortlist(*args, elf=elf, debug_elf=elf)
            with closing(sqlite3.connect(capture)) as db, db:
                db.execute("UPDATE window_self SET period=0 WHERE status='unresolved'")
            with self.assertRaisesRegex(ValueError, "window totals"):
                shortlist(*args)

    def test_sidecar_with_shared_context_and_unmapped_samples(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            native, capture = root / "native.db", root / "capture.db"
            elf, sched, bindings = root / "model", root / "schedule", root / "bindings"
            elf.write_bytes(b"test image")
            sched.write_text(json.dumps(dict(schema="v3-sentinel-1", region="nba", tasks=[
                dict(id=i, lane=i, deps=[], waits=[]) for i in (1, 2)])))
            bindings.write_text(json.dumps(dict(elf_sha256=digest(elf), bindings=[
                dict(task_id=i, symbol="shared", snapshot_sha256=digest(sched), evidence="fixture")
                for i in (1, 2)])))
            with closing(sqlite3.connect(native)) as db, db:
                db.executescript("""
                    CREATE TABLE functions(addr INTEGER, name TEXT, tier TEXT, size INTEGER);
                    INSERT INTO functions VALUES(1,'main','HOT',4),(8,'shared','HOT',16);
                    CREATE TABLE insns(addr INTEGER, func_addr INTEGER, mnem TEXT, ops TEXT);
                    INSERT INTO insns VALUES(8,8,'and','eax,edx'),(10,8,'ret','');
                    CREATE TABLE bbs(func_addr INTEGER,start_addr INTEGER,end_addr INTEGER,
                                     n_insns INTEGER,kind TEXT);
                    INSERT INTO bbs VALUES(8,8,10,1,'fall'),(8,10,11,1,'ret');
                    CREATE TABLE calls(caller_addr INTEGER,target_addr INTEGER);
                    CREATE TABLE tail_jumps(caller_addr INTEGER,target_addr INTEGER);
                    INSERT INTO tail_jumps VALUES(1,8);
                """)
                ingest(db, elf, [], None, None)
            with closing(sqlite3.connect(capture)) as db, db:
                db.execute("ATTACH DATABASE ? AS host", (str(native),))
                ingest(db, elf, [sched], None, bindings)
                db.executescript("""
                    INSERT INTO sample VALUES('cycles:u',8,8,70,2),('cycles:u',10,8,10,1),
                                             ('instructions:u',10,8,900,9);
                    INSERT INTO coverage VALUES('cycles:u','mapped',80,3),
                        ('cycles:u','unresolved',10,1),('cycles:u','other_dso',10,1);
                """)
            before = digest(native), digest(capture)
            result = shortlist(native, capture, "cycles:u")
            self.assertEqual(result["packed_screen"]["scalar_logic"],
                             dict(period=70, event_pct=70, mnemonics={"and": 70}))
            row, = result["functions"]
            self.assertEqual(row["self_pct"], 80)
            self.assertEqual(len(row["binding_context"]), 2)
            self.assertEqual(row["possible_path"], ["main", "shared"])
            self.assertEqual(row["block_footprint"]["blocks_for_90pct"], 2)
            self.assertEqual(row["block_footprint"]["top"][1]["start"], 10)
            self.assertEqual([ip["period"] for ip in row["top_ips"]], [70, 10])
            report = shortlist(native, capture, "cycles:u", groups={"one": "share", "two": "red"})
            self.assertEqual(report["symbol_cohorts"], {"<mixed>": {"period": 80, "self_pct": 80}})
            self.assertEqual(report["static_parent_context"][0]["parent"], "main")
            with self.assertRaisesRegex(ValueError, "no mapped"):
                shortlist(native, capture, "absent")
            with self.assertRaisesRegex(ValueError, "capture sidecar"):
                shortlist(native, native, "cycles:u")
            self.assertEqual(before, (digest(native), digest(capture)))
            other = root / "other.db"
            other.write_bytes(capture.read_bytes())
            with self.assertRaisesRegex(ValueError, "distinct capture"):
                shortlist(native, capture, "cycles:u", holdout=other)
            # Invert the dominant block. Re-ranking on the holdout would hide the shift.
            for path, first in ((capture, 75), (other, 5)):
                with closing(sqlite3.connect(path)) as db, db:
                    db.execute("""UPDATE sample SET period=CASE addr WHEN 8 THEN ? ELSE ? END
                                  WHERE event='cycles:u'""", (first, 80-first))
            checked = shortlist(native, capture, "cycles:u", holdout=other)
            self.assertEqual(checked["functions"][0]["block_footprint"]["holdout_selected_pct"], 6.25)
            with closing(sqlite3.connect(other)) as db, db:
                db.execute("UPDATE image SET sha256='different'")
            with self.assertRaisesRegex(ValueError, "different images"):
                shortlist(native, capture, "cycles:u", holdout=other)
            with closing(sqlite3.connect(capture)) as db, db:
                db.execute("UPDATE sample SET addr=11 WHERE addr=10")
            with self.assertRaisesRegex(ValueError, "mapped coverage"):
                shortlist(native, capture, "cycles:u")
            with closing(sqlite3.connect(capture)) as db, db:
                db.execute("UPDATE image SET sha256='wrong'")
            with self.assertRaisesRegex(ValueError, "different images"):
                shortlist(native, capture, "cycles:u")

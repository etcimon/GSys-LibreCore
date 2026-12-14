# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
from collections import Counter
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

from g6lc_family_plan import choose_objects, generated_name, measure, overlay_context, partition
from g6lc_hotpath_ingest import digest
from g6lc_hyp8_tuning import OUTPUT
from g6lc_sentinel_census import census


class FamilyTests(unittest.TestCase):
    def test_streamed_counts_do_not_merge_epochs_or_identical_basenames(self):
        with tempfile.TemporaryDirectory() as temp:
            before, after = Path(temp) / "before", Path(temp) / "after"
            for path, phase in ((before, " pre inline"), (after, "post inline")):
                header = dict(schema="v3-sentinel-dfg-1", module="leaf", phase=phase)
                nodes = [dict(id=0, op="SEL", file="x/a.sv", line=3)]
                if path == before:
                    nodes.append(dict(id=1, op="SEL", file="y/a.sv", line=3))
                path.write_text(json.dumps(header)[:-1] + ',"vertices":[\n'
                                + ',\n'.join(map(json.dumps, nodes)) + '\n]}\n')
            result = census([before, after], 5)["phases"]
            self.assertEqual(result["pre inline"]["vertices"], 2)
            self.assertEqual(result["post inline"]["vertices"], 1)
            self.assertEqual(len(result["pre inline"]["sources"]), 2)
            with self.assertRaisesRegex(ValueError, "duplicate"):
                census([before, before], 1)
            after.write_text(after.read_text()[:-3])
            with self.assertRaisesRegex(ValueError, "incomplete"):
                census([after], 1)

    def test_holdout_cannot_rerank_or_expand_the_plan(self):
        def capture(x, y):
            return dict(object_period={"x": x, "y": y}, selected_period=x+y,
                        coverage={"mapped": 90, "unresolved": 10})
        report = dict(training=capture(72, 18), validation=capture(1, 89))
        choose_objects(report, 80)
        self.assertEqual(report["objects"], ["x"])
        self.assertEqual(report["training"]["chosen_event_pct"], 72)
        self.assertEqual(report["validation"]["chosen_event_pct"], 1)

    def test_repeated_call_sites_do_not_multiply_sample_weight(self):
        self.assertEqual(generated_name("_Z4evalP6Vmodel"), "eval")
        self.assertIsNone(generated_name("_Z4evalP6Vmodel.constprop.0"))
        with closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                ATTACH DATABASE ':memory:' AS host;
                CREATE TABLE host.functions(addr INTEGER,name TEXT);
                INSERT INTO host.functions VALUES (1,'_Z4evalP6Vmodel'),(2,'_Z3fooP4eval'),
                                                   (3,'_Z3barv'),(4,'_Z4evalP6Vmodel.cold');
                CREATE TABLE sampled_function(event TEXT,func_addr INTEGER,weight INTEGER);
                INSERT INTO sampled_function VALUES ('i',1,31),('i',2,19),('i',3,7),('i',4,11);
            """)
            owners = {"eval": ["x.o"], "bar": ["x.o", "y.o"]}
            result = measure(db, "main", "i", owners, Counter({1: 32}), ["x.o", "y.o"])
            self.assertEqual(result["selected_period"], 31)
            self.assertEqual(result["repeated_site_period"], 31)
            self.assertEqual(result["ambiguous_period"], 7)
            self.assertEqual(result["outside_period"], 30)
            db.executescript("""
                CREATE TABLE folded_symbol(func_addr INTEGER,name TEXT);
                INSERT INTO folded_symbol VALUES (1,'_Z4evalP6Vmodel'),(1,'_Z5otherP6Vmodel');
            """)
            owners["other"] = ["y.o"]
            mixed = measure(db, "main", "i", owners, Counter(), ["x.o", "y.o"])
            self.assertEqual(mixed["ambiguous_period"], 38)
            self.assertEqual(mixed["selected_period"], 0)

    def test_mixed_overlay_and_stale_output(self):
        with tempfile.TemporaryDirectory() as temp:
            model = Path(temp)
            root = model / OUTPUT
            root.mkdir()
            classes = model / "Vmodel_classes.mk"
            classes.write_text("classes")
            for name in ("a.cpp", "b.cpp"):
                (model / name).write_text("input")
                (root / name).write_text("lowered")
            identity = dict(verilatorCommand="--cc",
                            inputs={p.name: digest(p) for p in model.iterdir() if p.is_file()})
            receipt = dict(identity=identity, counts={"a": [2, 0], "b": {"mux": 4, "rows": 10}},
                           outputs={p.name: digest(p) for p in root.iterdir()})
            (root / "manifest.json").write_text(json.dumps(receipt))
            hits, _ = overlay_context(model, classes, "--cc", ["a", "b"])
            weights = {"a.o": 1, "b.o": 50, "c.o": 30}
            rows = partition(weights, hits, weights)
            self.assertEqual(rows["mux+rows"]["containing_object_period"], 50)
            self.assertEqual(rows["packed-rows"]["hits"], {"packed-rows": 2})
            self.assertEqual(sum(r["containing_object_period"] for r in rows.values()), 81)
            (root / "a.cpp").write_text("drift")
            with self.assertRaisesRegex(ValueError, "stale overlay"):
                overlay_context(model, classes, "--cc", ["a", "b"])

"""Verify R/Python bundles against the original row space of two synthetic tubes."""
import csv
import gzip
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from uuid import uuid4

import numpy as np

from engine.desktop import Session
from engine.run import run
from examples.make_samples import create


class HandoffTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / "handoff"
        create(self.root / "inputs")
        paths = sorted(str(p) for p in (self.root / "inputs").glob("*.fcs"))
        self.session = Session(self.root)
        self.parent = "细胞, A"
        gate = dict(id=self.parent, parent="All", kind="rangeX", x="FSC-A", y="SSC-A",
                    bounds=[20, 50])  # Source rows 1, 2, 3, 4 in both tubes.
        self.doc = dict(schema=3, paths=paths, fingerprints=[], selected=0, mode="embedded",
                        gates=[gate], focus="All", scales={}, x="FSC-A", y="SSC-A", density=True)
        frame = self.session.execute("render", self.doc)
        self.sha = self.doc["fingerprints"] = [s["sha"] for s in frame["samples"]]
        self.ids = ["s_" + digest[:20] for digest in self.sha]
        self.groups = ['对照, "A"', "001"]

    def export(self, **runs):
        metadata = dict(groups=self.groups, omitted=[], **runs)
        (self.root / "handoff.json").write_text(json.dumps(metadata, ensure_ascii=False), encoding="utf-8")
        self.session.execute("handoff", self.doc)

    def table(self, name):
        opener = gzip.open if name.endswith(".gz") else open
        with opener(self.out / name, "rt", encoding="utf-8-sig", newline="") as stream:
            return list(csv.DictReader(stream))

    def umap(self, keys, xy):
        np.asarray(keys, dtype="<u4").tofile(self.root / "handoff-keys.u32")
        np.asarray(xy, dtype="<f4").tofile(self.root / "handoff-xy.f32")
        opts = dict(indices=[0, 1], features=["FITC-A", "PE-A"], parent=self.parent, limit=len(keys))
        return dict(id=str(uuid4()), options=opts, details=dict(count=len(keys), available=8),
                    fingerprints=self.sha.copy())

    def cluster(self, labels, algorithm="kmeans"):
        np.asarray(labels, dtype="<u4").tofile(self.root / "handoff-labels.u32")
        opts = dict(kind="clusters", indices=[1], features=["FITC-A", "PE-A"],
                    parent=self.parent, k=3, algorithm=algorithm)
        return dict(id=str(uuid4()), name="分群 1", options=opts, fingerprints=self.sha[1:])

    def test_gates_only_preserve_cleaned_and_undefined_rows_and_replay(self):
        self.doc["exclusions"] = {self.sha[0]: dict(channel="Time", intervals=[[.19, .21]])}
        self.doc["tubeGates"] = {self.sha[1]: dict(gates=[], histogramIDs=[])}
        self.export()
        for filename in ("README.md", "import.py", "import.R", "manifest.json", "plan.json"):
            self.assertGreater((self.out / filename).stat().st_size, 0)
        samples = self.table("samples.csv")
        self.assertEqual([(s["sample_id"], s["group"], s["acquired"], s["retained"]) for s in samples],
                         [(self.ids[0], self.groups[0], "6", "5"), (self.ids[1], self.groups[1], "6", "6")])
        rows = self.table("events.csv.gz")
        self.assertEqual([(r["sample_id"], int(r["row_index"])) for r in rows],
                         [(sid, i) for sid in self.ids for i in range(6)])
        self.assertEqual([r["All"] for r in rows], ["1", "0"] + ["1"] * 10)
        self.assertEqual([r["gate:" + self.parent] for r in rows], list("001110") + [""] * 6)
        for row in rows:
            self.assertEqual((row["umap_1"], row["umap_2"], row["cluster"]), ("", "", ""))
        self.assertEqual(self.table("cluster_counts.csv"), [])

        plan = json.loads((self.out / "plan.json").read_text(encoding="utf-8"))
        replay = self.root / "cli"
        run(self.doc["paths"], output=replay, plan=plan)
        for name in ("statistics.csv", "channels.csv"):
            with (replay / name).open(encoding="utf-8-sig", newline="") as stream:
                self.assertEqual(self.table(name), list(csv.DictReader(stream)))

    def test_sampled_coordinates_and_full_assignments_join_by_event_key(self):
        keys = [(1, 4), (0, 2), (1, 2)]
        xy = [(0., -2.25), (9., 3.5), (1., 7.)]
        labels = [(1, 4, 0), (1, 1, 2), (1, 3, 0), (1, 2, 0)]
        self.export(umap=self.umap(keys, xy), cluster=self.cluster(labels), biologicalIDs=["A,01", "001"])
        self.assertEqual([s["biological_id"] for s in self.table("samples.csv")], ["A,01", "001"])
        rows = self.table("events.csv.gz")
        self.assertEqual(len(rows), 12)
        coords = {(r["sample_id"], int(r["row_index"])): (float(r["umap_1"]), float(r["umap_2"]))
                  for r in rows if r["umap_1"] or r["umap_2"]}
        self.assertEqual(coords, {(self.ids[i], j): v for (i, j), v in zip(keys, xy)})
        self.assertEqual([r["cluster"] for r in rows], [""] * 7 + ["C3", "C1", "C1", "C1", ""])
        # The unselected tube is not a zero-count replicate. All four parent
        # events contribute, including the two missing from the UMAP preview.
        self.assertCountEqual([(r["sample_id"], r["cluster"], r["count"], r["parent_count"])
                               for r in self.table("cluster_counts.csv")],
                              [(self.ids[1], c, n, "4") for c, n in [("C1", "3"), ("C2", "0"), ("C3", "1")]])

    def test_flowsom_without_embedding_and_no_overwrite(self):
        self.export(cluster=self.cluster([(1, j, 1) for j in range(1, 5)], "flowsom"))
        self.assertEqual([r["cluster"] for r in self.table("events.csv.gz") if r["cluster"]], ["M2"] * 4)
        before = {p.name: p.read_bytes() for p in self.out.iterdir()}
        with self.assertRaises(ValueError):
            self.export()
        self.assertEqual({p.name: p.read_bytes() for p in self.out.iterdir()}, before)

    def test_reader_without_analysis_and_no_filter_on_gate_name(self):
        # A user gate may have the same name as an annotation column.
        self.doc["gates"][0]["id"] = "cluster"
        self.export()
        events = self.table("events.csv.gz")
        self.assertEqual(events[1]["gate:cluster"], "1")
        self.assertEqual(events[1]["cluster"], "")
        result = subprocess.run([sys.executable, "-I", str(self.out / "import.py")],
                                capture_output=True, text=True, check=True, timeout=30)
        self.assertIn("12 events", result.stdout)

    def test_inconsistent_source_does_not_publish(self):
        from unittest.mock import patch
        from engine import handoff

        def changed(*args):
            write(*args)
            Path(self.doc["paths"][0]).write_bytes(b"replaced")

        write = handoff._write
        with patch.object(handoff, "_write", side_effect=changed), self.assertRaises(ValueError):
            self.export()
        self.assertFalse(self.out.exists())

    def test_invalid_embeddings_never_publish(self):
        for case, key, value in (("duplicate", (0, 2), 1.), ("outside parent", (1, 0), 1.),
                                 ("row overflow", (1, 6), 1.), ("tube overflow", (2, 2), 1.),
                                 ("nonfinite", (1, 2), np.nan), ("wrong sample", (1, 2), 1.)):
            with self.subTest(case=case):
                embedding = self.umap([(0, 2), key], [(1., 2.), (3., value)])
                if case == "wrong sample":
                    embedding["fingerprints"].reverse()
                with self.assertRaises(ValueError):
                    self.export(umap=embedding)
                self.assertFalse(self.out.exists())

    def test_invalid_assignments_never_publish(self):
        for case, last in (("duplicate", (1, 3, 0)), ("outside parent", (1, 5, 0)),
                           ("unselected tube", (0, 4, 0)), ("unknown cluster", (1, 4, 3)),
                           ("incomplete", None), ("wrong sample", (1, 4, 0))):
            with self.subTest(case=case):
                labels = [(1, j, 0) for j in range(1, 4)]
                if last is not None:
                    labels.append(last)
                cluster = self.cluster(labels)
                if case == "wrong sample":
                    cluster["fingerprints"] = self.sha[:1]
                with self.assertRaises(ValueError):
                    self.export(cluster=cluster)
                self.assertFalse(self.out.exists())

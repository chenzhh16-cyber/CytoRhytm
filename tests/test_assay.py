"""Exercise the desktop command with tiny, fully specified synthetic FCS files."""
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import flowio
import numpy as np

from engine.desktop import Session
from engine.fcs import AnalysisError


class AssayTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        self.session = Session(directory)
        paths, hashes = [], []
        # First eight events are cells. Last two are beads, both bright in X.
        for i, x in enumerate(([-2, -1, 0, 0, 0, 0, 1, 2], [-2, -1, 0, 1, 2, 3, 4, 9])):
            data = np.array([8*[1] + [9, 9], x + [99, 99],
                             [-1, 0, -1, 0, -1, 0, -1, 0, -1, 0]], dtype="<f4")
            order = [0, 1, 2] if i == 0 else [2, 0, 1]
            names = ["FSC-A", "X", "Y"]
            path = directory / f"tube{i}.fcs"
            with path.open("xb") as handle:
                flowio.create_fcs(handle, data[order].T.ravel(), [names[j] for j in order])
            paths.append(str(path))
            hashes.append(hashlib.sha256(path.read_bytes()).hexdigest())

        def span(name, channel, lo, hi):
            return dict(id=name, kind="rangeX", parent="All", x=channel, y="X" if channel == "Y" else "Y", bounds=[lo, hi])

        gates = [span("cells", "FSC-A", 0, 2), span("beads", "FSC-A", 8, 10),
                 span("A", "X", 0, 100), span("D", "Y", 0, 1), span("empty", "X", 500, 600)]
        gates += [dict(id=q, kind="quadrant", parent="cells", x="X", y="Y", region=q, cuts=[0, 0])
                  for q in ("Q1", "Q2", "Q3", "Q4")]
        self.doc = dict(schema=3, paths=paths, fingerprints=hashes, mode="already", selected=0,
                        focus="All", x="X", y="Y", scales={}, gates=gates)

    def rows(self, kind, method, **kwargs):
        opts = dict(kind=kind, method=method, indices=[1], parent="cells")
        opts.update(kwargs)
        result = self.session.dispatch(dict(protocol=2, command="assay", project=self.doc, toolInput=opts))
        json.dumps(result, allow_nan=False)
        return result["result"]["rows"]

    def test_boolean_parent_and_order(self):
        for op, count in [("AND", 3), ("OR", 7), ("NOT", 2), ("XOR", 4)]:
            values = self.rows("boolean", op, gates=["A"] if op == "NOT" else ["A", "D"])[0]["values"]
            self.assertEqual(values, dict(count=count, parent_n=8, pct_parent=100*count/8))
        patterns = self.rows("boolean", "patterns", gates=["A", "D", "empty"])
        self.assertEqual(len(patterns), 8)
        self.assertEqual({r["item"]: r["values"]["count"] for r in patterns if r["values"]["count"]},
                         {"---": 1, "-+-": 1, "+--": 3, "++-": 3})
        self.assertEqual(sum(r["values"]["pct_parent"] for r in patterns), 100)
        self.assertEqual(self.rows("boolean", "XOR", gates=["A", "D", "Q2"])[0]["values"]["count"], 7)

    def test_control_zero_negative_and_reordered_columns(self):
        x, y = self.rows("mfi", "median", reference=0, features=["X", "Y"])
        self.assertEqual(x["status"], "zeroControl")
        self.assertEqual(x["values"], dict(parent_n=8, reference_n=8, reference_mfi=0, mfi=1.5, delta_mfi=1.5))
        self.assertEqual(y["values"]["ratio"], 1)
        mean = self.rows("mfi", "mean", reference=0, features=["X"])[0]
        self.assertEqual(mean["values"]["mfi"], 2)
        self.assertEqual(mean["values"]["delta_mfi"], 2)

    def test_percentile_ties_and_untransformed_values(self):
        self.doc["scales"] = {"X": "logicle"}
        control, sample = self.rows("positive", "percentile", indices=[0, 1], reference=0,
                                    features=["X"], percentile=50)
        self.assertEqual(control["values"]["threshold"], 0)
        self.assertEqual(control["values"]["count"], 2)
        self.assertEqual(sample["values"]["count"], 5)
        self.assertEqual(sample["values"]["pct_parent"], 62.5)

    def test_absolute_volume_beads_and_undefined(self):
        args = dict(volume=4, dilution=2)
        self.assertEqual(self.rows("absolute", "volume", **args)[0]["values"]["events_per_uL"], 4)
        for gate, expected in [("beads", "ok"), ("empty", "noBeads"), ("A", "overlap")]:
            row = self.rows("absolute", "beads", gates=[gate], beadsAdded=100, **args)[0]
            self.assertEqual(row["status"], expected)
            self.assertEqual(row["values"].get("events_per_uL"), 200 if expected == "ok" else None)

    def test_apoptosis_thresholds_match_existing_gates(self):
        cuts = self.rows("apoptosis", "cuts", features=["X", "Y"], cuts=[0, 0])
        gates = self.rows("apoptosis", "gates", gates=["Q4", "Q3", "Q2", "Q1"])
        self.assertEqual(cuts, gates)
        self.assertEqual([r["values"]["count"] for r in cuts], [1, 3, 3, 1, 6])
        self.assertEqual(cuts[-1]["values"]["pct_parent"], 75)
        for last in ("empty", "D", "beads"):
            invalid = self.rows("apoptosis", "gates", gates=["Q4", "Q3", "Q2", last])
            self.assertEqual(invalid[0]["status"], "partition")
            self.assertNotIn("pct_parent", invalid[0]["values"])

    def test_independent_missing_and_empty_gates(self):
        self.doc["tubeGates"] = {self.doc["fingerprints"][0]: dict(gates=[])}
        row = self.rows("mfi", "median", reference=0, features=["X"])[0]
        self.assertEqual(row["status"], "missingControl")
        self.assertEqual(row["values"], dict(parent_n=8, mfi=1.5))
        absent, empty = self.rows("boolean", "NOT", indices=[0, 1], parent="empty", gates=["A"])
        self.assertEqual(absent["status"], "missing")
        self.assertEqual(absent["values"], {})
        self.assertEqual(empty["status"], "empty")
        self.assertEqual(empty["values"], dict(parent_n=0, count=0))
        self.doc.pop("tubeGates")
        row = self.rows("positive", "percentile", parent="empty", percentile=99, reference=0, features=["X"])[0]
        self.assertEqual(row["status"], "emptyControl")
        self.assertNotIn("count", row["values"])

    def test_invalid_inputs(self):
        cases = [("boolean", "AND", dict(gates=["A", "A"])),
                 ("boolean", "NOT", dict(gates=["A", "D"])),
                 ("positive", "percentile", dict(reference=0, features=["X"], percentile=101)),
                 ("absolute", "volume", dict(volume=0, dilution=1)),
                 ("absolute", "volume", dict(volume=float("inf"), dilution=1)),
                 ("apoptosis", "cuts", dict(features=["X", "X"], cuts=[0, 0])),
                 ("mfi", "mean", dict(features=["X"], reference=-1)),
                 ("mfi", "median", dict(features=["FSC-A"], reference=0))]
        for kind, method, args in cases:
            with self.subTest(kind=kind, method=method, args=args), self.assertRaises(AnalysisError):
                self.rows(kind, method, **args)

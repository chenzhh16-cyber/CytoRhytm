"""Independent synthetic FCS, no workspace files or packaged worker required."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import flowio
import numpy as np
from scipy.stats import ttest_ind

from engine.desktop import Session
from engine.differential import run
from engine.fcs import AnalysisError


class DifferentialTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.session = Session(self.folder)
        paths, hashes, tubes, labels = [], [], [], []
        self.names = ["FSC-A", "SSC-A", "Blue-A", "Red-A"]
        self.data = []
        # Index 1 was never clustered. Index 5 was clustered but is excluded.
        for i, (size, count) in enumerate([(10, 2), (9, 5), (12, 3), (20, 4), (20, 9),
                                            (19, 12), (10, 4), (13, 8), (10, 0), (0, 0), (1, 1)]):
            row = np.arange(2 * size + 2)
            x = np.where((row % 2 == 1) & (row < size * 2), 10, 50)
            data = np.column_stack((x, row + 10, row + i * 3 - 10, row + 100 * i)).astype("<f4")
            self.data.append(data)
            path = self.folder / f"synthetic{i}.fcs"
            order = [3, 2, 0, 1] if i % 2 else list(range(4))
            with path.open("xb") as stream:
                flowio.create_fcs(stream, data[:, order].ravel(), [self.names[j] for j in order])
            paths.append(str(path))
            hashes.append(hashlib.sha256(path.read_bytes()).hexdigest())
            if i != 1:
                tubes.append(dict(index=i, sha=hashes[i], arm=0 if i == 5 or i >= 8 else 1 if i < 4 else 2,
                                  replicate=f"S{i}", sizes=[count, size-count]))
                labels.extend((i, j * 2 + 1, int(j >= count)) for j in range(size))
        self.labels = np.asarray(labels, dtype="<u4")
        self.path = self.folder / "tool-labels.bin"
        self.labels.tofile(self.path)
        self.doc = dict(schema=3, paths=paths, fingerprints=hashes, mode="already", selected=0, focus="All",
                        x="FSC-A", y="SSC-A", scales={name: "linear" for name in self.names},
                        gates=[dict(id="Parent", parent="All", kind="rectangle", x="FSC-A", y="SSC-A",
                                    bounds=[2, 20, 0, 100])])
        self.options = dict(k=2, tubes=tubes, markers=self.names[2:], minimum=2, parent="Parent",
                            adjusted=False, confirmed=True)
        self.session.evaluate(self.doc)

    def result(self):
        result = run(self.session, self.doc, self.options)
        json.dumps(result, allow_nan=False)
        return result

    def test_full_parent_equal_tube_weight_bh(self):
        result = self.result()
        self.assertEqual(result["indices"], [0, 2, 3, 4, 6, 7])
        self.assertEqual(result["tested"], 6)
        freq, blue, red = result["rows"][:3]
        np.testing.assert_allclose(freq["values"], [20, 25, 20, 45, 40, 800/13])
        self.assertAlmostEqual(freq["meanA"], 65/3)
        self.assertAlmostEqual(freq["effect"], np.mean([45, 40, 800/13]) - 65/3)
        np.testing.assert_allclose(blue["values"], [-8, -1, 3, 11, 12, 19])
        np.testing.assert_allclose(red["values"], [2, 203, 304, 409, 604, 708])
        rows = result["rows"]
        for row in rows:
            values = row["values"]
            self.assertAlmostEqual(row["p"], ttest_ind(values[:3], values[3:], equal_var=False).pvalue)
        ordered = sorted(rows, key=lambda r: r["p"])
        for i, row in enumerate(ordered):
            self.assertAlmostEqual(row["q"], min(1., min(r["p"] * 6 / j
                                                       for j, r in enumerate(ordered, 1) if j > i)))

    def test_missing_rare_small_and_constant(self):
        for t in self.options["tubes"]:
            t["arm"] = {0: 1, 8: 2, 9: 2, 10: 1}.get(t["index"], 0)
        self.options["minimum"] = 3
        result = self.result()
        self.assertEqual(result["tested"], 0)
        freq, blue = result["rows"][:2]
        self.assertEqual(freq["values"], [20., 0., None, 100.])
        self.assertEqual(freq["states"], ["rare", "rare", "emptyParent", "smallParent"])
        self.assertEqual((freq["nA"], freq["nB"], freq["issue"], freq["effect"]), (1, 1, "small", -20))
        self.assertEqual(blue["states"], ["low", "absent", "emptyParent", "low"])
        self.assertEqual(blue["issue"], "missing")
        self.assertNotIn("p", blue)
        self.assertNotIn("effect", blue)
        for t in self.options["tubes"]:
            t["sizes"] = [sum(t["sizes"]), 0]
            t["arm"] = 1 if t["index"] < 4 else 2
        self.labels[:, 2] = 0
        self.labels.tofile(self.path)
        row = self.result()["rows"][0]
        self.assertEqual(row["issue"], "constant")
        self.assertNotIn("q", row)

    def test_original_adjustment_in_both_directions(self):
        adjustment = dict(detectors=self.names[2:], matrix=[[1, .25], [0, 1]])
        self.options.update(adjusted=True, residual=adjustment)
        expected = self.result()["rows"][2]
        self.assertAlmostEqual(expected["values"][1], 203 + .25)
        self.assertNotIn("residual", self.doc)
        self.doc["residual"] = self.options.pop("residual")
        self.options["adjusted"] = False
        self.session.evaluate(self.doc)
        self.assertEqual(self.result()["rows"][2]["values"][1], 203)
        self.assertEqual(self.doc["residual"], adjustment)

    def test_reject_changed_inputs_and_incomplete_labels(self):
        for key, value in [("confirmed", False), ("minimum", 0), ("markers", ["Missing"]),
                           ("parent", "All"), ("adjusted", True)]:
            with self.subTest(key=key), self.assertRaises(AnalysisError):
                run(self.session, self.doc, dict(self.options, **{key: value}))
        for key, value in [("replicate", " s0 "), ("arm", 3), ("sha", "different"),
                           ("sizes", [4, 8]), ("index", 0)]:
            opts = deepcopy(self.options)
            opts["tubes"][1][key] = value
            with self.subTest(key=key), self.assertRaises(AnalysisError):
                run(self.session, self.doc, opts)
        for column, value in enumerate([1, 2, 8]):
            bad = self.labels.copy()
            bad[0, column] = value
            bad.tofile(self.path)
            with self.assertRaises(AnalysisError):
                self.result()
        self.labels[:-1].tofile(self.path)
        with self.assertRaises(AnalysisError):
            self.result()

    def test_kmeans_with_sampled_training(self):
        self._check_clustering("kmeans")

    def test_flowsom_with_sampled_training(self):
        self._check_clustering("flowsom")

    def _check_clustering(self, method):
        options = dict(kind="clusters", algorithm=method, side=3, features=self.names[2:], markers=self.names[2:],
                       indices=[0, 2, 3, 4, 6, 7], parent="Parent", perTube=5, k=2, seed=37)
        report = self.session.dispatch(dict(protocol=2, command="report", project=self.doc, analysis=options))
        self.assertEqual(report["training"], 30)
        self.options["tubes"] = [t for t in self.options["tubes"] if t["arm"]]
        for t, row in zip(self.options["tubes"], report["rows"], strict=True):
            t["sizes"] = row["sizes"]
        labels = np.fromfile(self.folder / "clusters.u32", dtype="<u4").reshape(-1, 3)
        self.assertEqual(len(labels), 85)
        labels.tofile(self.path)
        self.session.evaluate(self.doc)
        result = self.result()
        for row in result["rows"]:
            for i, value in zip(result["indices"], row["values"]):
                ids = labels[labels[:, 0] == i]
                indices = ids[ids[:, 2] == row["cluster"], 1]
                if not row["marker"]:
                    self.assertAlmostEqual(value, 100 * len(indices) / len(ids))
                elif len(indices):
                    self.assertAlmostEqual(value, np.median(self.data[i][indices, self.names.index(row["marker"])]))
                else:
                    self.assertIsNone(value)

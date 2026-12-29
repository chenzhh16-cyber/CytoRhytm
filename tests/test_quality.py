"""Synthetic tubes only. Exercise the desktop command and the numerical edge cases."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import flowio
import numpy as np

from engine.desktop import Session
from engine.fcs import AnalysisError
from engine.quality import run


class QualityTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.session = Session(self.root)
        self.doc = dict(schema=2, paths=[], fingerprints=[], selected=0, mode="raw",
                        gates=[], focus="All", scales={}, x="", y="", density=True)

    def add(self, signal, time=None, *, seconds=True):
        names = ["FSC-A", "FITC-A"]
        cols = [np.arange(len(signal)) + 1, signal]
        if time is not None:
            names.append("Time")
            cols.append(time)
        path = self.root / f"tube{len(self.doc['paths'])}.fcs"
        with path.open("xb") as stream:
            flowio.create_fcs(stream, np.column_stack(cols).ravel(), names,
                              metadata_dict={"timestep": "0.01"} if seconds and time is not None else {})
        self.doc["paths"].append(str(path))

    def report(self, **kwargs):
        options = dict(mode="acquisition", channel="FITC-A", bins=10)
        options.update(kwargs)
        message = dict(protocol=2, command="quality", project=self.doc, toolInput=options)
        result = self.session.dispatch(message)["result"]
        json.dumps(result, allow_nan=False)
        return result["tubes"]

    def test_clock_gap_drift_and_manual_cleaning(self):
        time = np.arange(1000)
        time = time[(time < 200) | (time >= 300)]
        signal = np.where(time // 100 == 5, 40, 10)
        self.add(signal, time)
        self.add(np.ones(1000), np.arange(1000))
        self.session.evaluate(self.doc)
        sha = self.session.prepared[0].sample.fingerprint
        self.doc["fingerprints"] = [p.sample.fingerprint for p in self.session.prepared]
        self.doc.update(exclusions={sha: dict(channel="Time", intervals=[[4, 6]])})
        self.session.evaluate(self.doc)
        before = self.session.masks[0]["All"].copy()
        a, b = self.report()
        self.assertEqual(a["total"], 900)
        self.assertEqual(a["unit"], "s")
        self.assertAlmostEqual(a["bins"][-1]["end"], 9.99)
        self.assertAlmostEqual(a["bins"][0]["rate"], 100 / 0.999)
        self.assertEqual(a["bins"][2]["flags"], ["gap"])
        self.assertNotIn("median", a["bins"][2])
        self.assertEqual(a["bins"][5]["flags"], ["shift"])
        self.assertEqual(sum(x["count"] for x in a["bins"]), 900)
        self.assertTrue(all(not x["flags"] for x in b["bins"]))
        self.assertLess(before.sum(), 900)
        np.testing.assert_array_equal(before, self.session.masks[0]["All"])

    def test_burst_and_drop(self):
        counts = [100, 100, 5, 300] + [100] * 6
        time = np.concatenate([np.linspace(100*i, 100*i+99, n) for i, n in enumerate(counts)])
        self.add(np.ones(len(time)), time)
        bins = self.report()[0]["bins"]
        self.assertEqual(bins[2]["flags"], ["low"])
        self.assertEqual(bins[3]["flags"], ["high"])

    def test_restarted_and_flat_clocks(self):
        self.add(np.arange(500), np.tile(np.arange(250), 2))
        self.add(np.arange(500), np.zeros(500))
        a, b = self.report()
        self.assertIn("reversed", a["issues"])
        self.assertIn("flatTime", b["issues"])
        for item in [a, b]:
            self.assertEqual(item["unit"], "index")
            self.assertEqual(item["bins"][0]["median"], 24.5)
            self.assertNotIn("rate", item["bins"][0])

    def test_no_clock_small_sample(self):
        self.add([0, 1, 4])
        a = self.report()[0]
        self.assertEqual(a["issues"], ["noTime", "fewBins"])
        self.assertEqual(len(a["bins"]), 1)
        with self.assertRaises(AnalysisError):
            self.report(bins=201)
        with self.assertRaises(AnalysisError):
            self.report(channel="Absent")

    def test_coarse_unscaled_ticks_and_boundaries(self):
        clock = np.repeat(np.arange(41), 100)
        self.add(np.arange(len(clock)), clock, seconds=False)
        a = self.report(bins=200)[0]
        self.assertEqual(a["unit"], "ticks")
        self.assertEqual(len(a["bins"]), 10)
        self.assertEqual(a["bins"][0]["count"], 400)
        self.assertEqual(a["bins"][0]["rate"], 100)
        self.assertEqual(a["bins"][-1]["count"], 500)
        self.assertEqual(sum(b["count"] for b in a["bins"]), len(clock))
        self.assertTrue(all(not b["flags"] for b in a["bins"]))
        with self.assertRaises(AnalysisError):
            self.report(channel="Time")

    def test_per_tube_channel_order_and_wsp_time(self):
        self.add(np.full(1000, 9), np.arange(1000))
        path = self.root / "reordered.fcs"
        with path.open("xb") as stream:
            flowio.create_fcs(stream, np.column_stack((np.arange(1000), np.arange(1000)+1,
                              np.full(1000, 42))).ravel(), ["Time", "FSC-A", "FITC-A"],
                              metadata_dict={"timestep": "0.01"})
        self.doc["paths"].append(str(path))
        self.session.evaluate(self.doc)
        self.doc["fingerprints"] = [p.sample.fingerprint for p in self.session.prepared]
        self.doc["wspTime"] = {self.doc["fingerprints"][1]: {"gain": 0.2}}
        a, b = self.report()
        self.assertEqual(a["bins"][0]["median"], 9)
        self.assertEqual(b["bins"][0]["median"], 42)
        self.assertAlmostEqual(a["bins"][-1]["end"], 9.99)
        self.assertAlmostEqual(b["bins"][-1]["end"], 199.8)

    def matrix(self, mode, data):
        self.session.prepared = (None,) * len(data)
        result = run(self.session, {}, dict(mode=mode, indices=list(range(len(data))), matrix=data))
        json.dumps(result, allow_nan=False)
        return result

    def test_common_pairs_ties_and_constants(self):
        values = [[1, 1, None, 4], [1, 2, None, 4], [2, 3, 0, 4], [3, 4, 5, 4],
                  [None, -50, None, 4]]
        pearson = self.matrix("pearson", values)["pairs"]
        self.assertEqual(pearson[0]["n"], 4)
        self.assertAlmostEqual(pearson[0]["r"], np.corrcoef([1, 1, 2, 3], [1, 2, 3, 4])[0, 1])
        self.assertEqual(pearson[1]["n"], 2)
        self.assertNotIn("r", pearson[1])
        self.assertNotIn("r", pearson[2])
        r = self.matrix("spearman", values)["pairs"][0]["r"]
        self.assertAlmostEqual(r, np.corrcoef([1.5, 1.5, 3, 4], [1, 2, 3, 4])[0, 1])

    def test_pca_reconstructs_standardized_input(self):
        values = [[1, 12, 6, None], [2, 200, 6, None], [3, 30, 6, None],
                  [4, 132, 6, None], [0, None, 6, None]]
        p = self.matrix("pca", values)["pca"]
        self.assertEqual(p["features"], [0, 1])
        self.assertEqual(p["rows"], [0, 1, 2, 3])
        x = np.array(values, float)[:4, :2]
        z = (x - x.mean(axis=0)) / x.std(axis=0, ddof=1)
        np.testing.assert_allclose(np.array(p["scores"]) @ np.array(p["weights"]).T, z)
        self.assertAlmostEqual(sum(p["variance"]), 1)
        self.assertAlmostEqual(p["variance"][0], (1 + abs(np.corrcoef(x.T)[0, 1])) / 2)

    def test_rank_one_and_incomplete(self):
        p = self.matrix("pca", [[1, 3], [2, 2], [3, 1]])["pca"]
        self.assertEqual(p["variance"], [1.0])
        p = self.matrix("pca", [[1, 3], [2, 2], [3, None], [None, 8]])["pca"]
        self.assertEqual(p["scores"], [])
        self.assertEqual(p["rows"], [0, 1])
        with self.assertRaises(AnalysisError):
            self.matrix("pearson", [[2, 3], [1, 4], [5]])


if __name__ == "__main__":
    unittest.main()

"""Synthetic desktop protocol and calculation progress, including CPU-only CI."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np

from engine.desktop import Session, progress_reporter
from engine import reduction
from engine.fcs import read_sample, AnalysisError
from examples.make_workbench import create


class AnalysisProgressTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.doc = json.loads(create(self.root / "samples", (800, 1200)).read_text())
        self.session = Session(self.root)
        self.opts = dict(indices=[0, 1], features=["Blue-A", "Red-A", "Green-A"],
                         limit=1500, parent="All", epochs=12, seed=37)

    def request(self, command, **params):
        return dict(protocol=2, serial=47, project=self.doc, command=command, **params)

    def track(self, msg):
        updates = []
        def report(stage, current=None, total=None, **extra):
            updates.append((stage, current, total, extra))
        result = self.session.dispatch(msg, progress=report)
        return result, updates

    def test_clustering_matches_uninstrumented_fit_and_stability(self):
        for algorithm, stage, total in [("flowsom", "som", 18000), ("kmeans", "kmeans", 12)]:
            with self.subTest(algorithm=algorithm):
                opts = dict(self.opts, kind="clusters", algorithm=algorithm, side=6, k=4, stability=True)
                msg = self.request("report", analysis=opts)
                expected = self.session.dispatch(msg)
                path = self.root / "clusters.u32"
                labels = path.read_bytes()
                actual, updates = self.track(msg)
                self.assertEqual(actual, expected)
                self.assertEqual(path.read_bytes(), labels)
                for run in range(1, 4):
                    steps = [i for s, i, n, info in updates if s == stage and n == total
                             and info == dict(run=run, runs=3)]
                    self.assertGreater(len(steps), 2)
                    self.assertEqual(steps, sorted(set(steps)))
                    self.assertEqual((steps[0], steps[-1]), (0, total))
                self.assertIn(("features", 6, 6, {}), updates)
                self.assertIn(("medians", 3, 3, {}), updates)
                self.assertEqual(updates[-1], ("write", None, None, {}))
                if algorithm == "flowsom":
                    _, recut = self.track(self.request("report", analysis=dict(opts, k=5),
                                                       prototype=actual["model"]))
                    self.assertEqual([i for s, i, n, _ in recut if s == "meta" and n == 100], list(range(101)))
                    self.assertFalse(any(s == "som" or info for s, _, _, info in recut))

    def test_umap_pipe_survives_diagnostic_redirect_and_throttling(self):
        def fit(values, **options):
            print("UMAP diagnostic")
            options["progress"]("umapFit")
            return values[:, :2], 0.1

        output = StringIO()
        with redirect_stdout(output), patch("engine.desktop.monotonic", return_value=1), \
                patch("engine.reduction.embed", side_effect=fit), patch("sys.stderr", StringIO()):
            result = self.session.dispatch(self.request("umap", options=self.opts),
                                           progress=progress_reporter(47))
        self.assertEqual(result["count"], 1500)
        self.assertEqual(np.fromfile(self.root / "umap.f32", "<f4").size, 3000)
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertTrue(all(e["protocol"] == 2 and e["serial"] == 47 for e in events))
        updates = [e["progress"] for e in events]
        self.assertIn({"stage": "umapInit"}, updates)
        self.assertIn({"stage": "umapFit"}, updates)
        self.assertFalse(any(p["stage"] == "umapEpochs" for p in updates))
        self.assertEqual([p["current"] for p in updates if p["stage"] == "features"], [0, 6])
        self.assertEqual(updates[-1], {"stage": "write"})

    def test_opt_in_failure_and_next_request(self):
        good = self.request("report", analysis=dict(self.opts, kind="clusters", k=4))
        bad = self.request("umap", options=dict(self.opts, epochs=1))
        requests = [good, dict(bad, serial=48, analysisProgress=True),
                    dict(good, serial=49, analysisProgress=True), dict(good, serial=50)]
        result = subprocess.run([sys.executable, "-B", "-m", "engine.desktop", str(self.root)],
                                input="".join(json.dumps(r) + "\n" for r in requests),
                                text=True, capture_output=True, check=True, timeout=30)
        lines = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([l["serial"] for l in lines if "progress" not in l], [47, 48, 49, 50])
        self.assertEqual({l["serial"] for l in lines if "progress" in l}, {48, 49})
        self.assertEqual([l["serial"] for l in lines if "error" in l], [48])
        self.assertEqual(lines[0]["rows"], lines[-1]["rows"])
        self.assertIn("kmeans", [l["progress"]["stage"] for l in lines if "progress" in l])

    def test_spread_curve_scale_and_endpoints(self):
        np.testing.assert_allclose(reduction.curve_parameters(1., .1), (1.5769436, .89506072), rtol=1e-6)
        for spread in (.01, .1, .2, 1., 4., 5., 10., 100.):
            for ratio in (0., .02, .1, .5, 1.):
                a, b = reduction.curve_parameters(spread, ratio * spread)
                unit_a, unit_b = reduction.curve_parameters(1., ratio)
                self.assertGreater(min(a, b), 0)
                np.testing.assert_allclose((a * spread ** (2*b), b), (unit_a, unit_b), rtol=1e-6)
        with self.assertRaisesRegex(AnalysisError, "spread"):
            reduction.curve_parameters(1e60, .1)

    def test_subset_warm_retry_and_parent_invalidation(self):
        self.doc["gates"].append(dict(id="unrelated", parent="All", kind="rangeX",
                                      x="Blue-A", y="Red-A", bounds=[0., .5]))
        sha = self.doc["fingerprints"][1]
        gate = dict(self.doc["gates"][0], id="local", bounds=[0, 80000, 0, 90000])
        self.doc["tubeGates"] = {sha: dict(gates=[gate, self.doc["gates"][1]])}
        opts = dict(self.opts, indices=[1], parent="local", limit=150)
        ref = Session(self.root)
        ref.evaluate(self.doc)
        keys, _ = reduction.select_rows(ref, opts)
        expected = reduction.gather(ref, keys, opts["features"])
        expected -= expected.mean(axis=0, dtype=float)
        expected /= reduction.gather(ref, keys, opts["features"]).std(axis=0, dtype=float)
        def run(**changes):
            return self.track(self.request("umap", options=dict(opts, **changes)))
        with patch("engine.reduction.embed", side_effect=lambda v, **kw:(v[:, :2], 0.1)) as embed, \
                patch("engine.desktop.read_sample", wraps=read_sample) as read:
            _, updates = run()
            for stage in ("read", "prepare", "gates"):
                self.assertIn((stage, 0, 1, {}), updates)
                self.assertIn((stage, 1, 1, {}), updates)
            self.assertEqual(set(self.session.masks[0]), {"All", "local"})
            np.testing.assert_array_equal(embed.call_args.args[0], expected)
            np.testing.assert_array_equal(np.fromfile(self.root/"keys.u32","<u4").reshape(-1,2), keys)
            self.session.dispatch(self.request("link", color="Blue-A"))
            self.assertEqual((self.root/"linked.f32").stat().st_size, len(keys)*16)
            self.doc["gates"][1]["bounds"][0] = .1
            _, retry = run(spread=5)
            self.assertFalse(any(s in ("read", "gates", "prepare", "features", "scale") for s,*_ in retry))
            self.assertEqual(read.call_count, 1)
            self.assertIs(embed.call_args_list[0].args[0], embed.call_args.args[0])
            gate["bounds"][1] = 65000
            _, changed = run(spread=5)
            self.assertIn("features", [s for s,*_ in changed])
            _, changed = run(seed=99)
            self.assertIn("features", [s for s,*_ in changed])
            self.doc["fingerprints"][1] = "0"*64
            with self.assertRaises(AnalysisError):
                run()

    def test_cold_link_and_clustering_preserve_original_tube_ids(self):
        opts = dict(self.opts, kind="clusters", indices=[1], algorithm="kmeans", k=3,
                    limit=100, parent="Region A")
        result, _ = self.track(self.request("report", analysis=opts))
        labels = np.fromfile(self.root/"clusters.u32", "<u4").reshape(-1,3)
        self.assertEqual(result["rows"][0]["index"], 1)
        self.assertEqual(result["training"], 100)
        self.assertEqual(len(labels), result["rows"][0]["count"])
        self.assertTrue(len(labels) > result["training"] and np.all(labels[:, 0] == 1))
        labels[:, :2].tofile(self.root/"keys.u32")
        self.doc["focus"] = "Region A"
        link = self.request("link", color="Blue-A")
        self.session.dispatch(link)
        expected = (self.root/"linked.f32").read_bytes()
        cold = Session(self.root)
        with patch("engine.desktop.read_sample", wraps=read_sample) as read:
            cold.dispatch(link)
            self.assertEqual(expected, (self.root/"linked.f32").read_bytes())
            self.doc.update(focus="All", gates=[])
            cold.dispatch(link)
            self.assertEqual(read.call_count, 1)
        self.assertEqual(set(cold.masks[0]), {"All"})

    def test_sample_ids_match_full_mask_and_cache_respects_cleaning(self):
        self.doc = json.loads(create(self.root/"clock", (800, 1200), with_time=True).read_text())
        opts = dict(self.opts, limit=400)
        self.session.evaluate(self.doc)
        baseline = SimpleNamespace(masks=[{"All":mask["All"]} for mask in self.session.masks])
        expected, _ = reduction.select_rows(baseline, opts)
        with patch("engine.reduction.embed", side_effect=lambda v, **kw:(v[:, :2], 0.1)):
            self.track(self.request("umap", options=opts))
            np.testing.assert_array_equal(expected,np.fromfile(self.root/"keys.u32", "<u4").reshape(-1,2))
            self.doc["exclusions"] = {self.doc["fingerprints"][0]:dict(channel="Time", intervals=[[0., .25]])}
            _, updates = self.track(self.request("umap", options=opts))
            self.assertIn("features", [s for s,*_ in updates])
            observed = np.fromfile(self.root/"keys.u32", "<u4").reshape(-1,2)
            self.assertTrue(np.all(observed[observed[:,0] == 0,1] >= 250))

"""Synthetic desktop protocol and calculation progress, including CPU-only CI."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine.desktop import Session, progress_reporter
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
                    self.assertIn(("meta", None, None, {}), recut)
                    self.assertFalse(any(s == "som" or info for s, _, _, info in recut))

    def test_umap_pipe_survives_diagnostic_redirect_and_throttling(self):
        def fit(values, **options):
            print("MLX diagnostic")
            for i in range(options["epochs"] + 1):
                options["progress"]("umapEpochs", i, options["epochs"])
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
        self.assertEqual([p["current"] for p in updates if p["stage"] == "umapEpochs"], [0, 12])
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

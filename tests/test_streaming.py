"""Exact row lookup and full-parent clustering, independent of memory/block sizes."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import get_ident
import unittest
from unittest.mock import patch

import numpy as np
from scipy.cluster.vq import vq

from engine import clustering, reduction, statistics
from engine.desktop import Session
from engine.fcs import AnalysisError
from examples.make_workbench import create


class StreamingTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.doc = json.loads(create(self.root/"tubes", (1200, 3100)).read_text())
        self.s = Session(self.root)
        self.s.execute("render", self.doc)
        self.features = ["Blue-A", "Orange-A", "Red-A", "FSC-A"]
        self.opts = dict(indices=[0, 1], features=self.features, parent="All", limit=0, perTube=151,
                         side=5, k=4, epochs=3, algorithm="flowsom", stability=True)

    def test_local_columns_and_cache_hits(self):
        keys, _ = reduction.select_rows(self.s, self.opts)
        for transform in ("logicle", "wide", "linear", "asinh"):
            self.s.cache_columns()
            with patch("engine.reduction.gate_column", wraps=reduction.gate_column) as local:
                actual = reduction.gather(self.s, keys, self.features, transform=transform, dtype=float)
                self.assertEqual([len(call.kwargs["rows"]) for call in local.call_args_list], [151]*8)
            self.assertFalse(self.s.columns.entries)
            expected = np.vstack([np.column_stack([
                self.s.columns(i, name, "linear" if name == "FSC-A" else transform)[0][keys[keys[:, 0] == i, 1]]
                for name in self.features]) for i in (0, 1)])
            self.assertEqual(expected.tobytes(), actual.tobytes())
            with patch("engine.reduction.gate_column", side_effect=AssertionError("cache miss")):
                cached = reduction.gather(self.s, keys, self.features, transform=transform, dtype=float)
            self.assertEqual(cached.tobytes(), actual.tobytes())
        self.s.cache_columns()
        dense, _ = reduction.select_rows(self.s, dict(self.opts, indices=[0], perTube=900))
        reduction.gather(self.s, dense, self.features)
        self.assertIn((0, "Blue-A", "logicle"), self.s.columns.entries)

    def test_link_only_transforms_mapped_rows(self):
        self.s.cache_columns()
        doc = dict(self.doc, x="Blue-A", y="Red-A")
        keys, _ = reduction.select_rows(self.s, self.opts)
        keys.tofile(self.root/"keys.u32")
        with patch("engine.reduction.gate_column", wraps=reduction.gate_column) as local:
            reduction.link(self.s, doc, {})
        self.assertEqual([len(call.kwargs["rows"]) for call in local.call_args_list], [151]*4)
        result = (self.root/"linked.f32").read_bytes()
        for i in (0, 1):
            for name in (doc["x"], doc["y"]):
                self.s.columns(i, name, "logicle")
        reduction.link(self.s, doc, {})
        self.assertEqual((self.root/"linked.f32").read_bytes(), result)

    def test_nearest_vq_and_cancellation(self):
        rng = np.random.default_rng(14)
        for dtype in (np.float32, np.float64):
            x = rng.normal(size=(45000, 12)).astype(np.float32)
            codes = rng.normal(size=(100, 12)).astype(dtype)
            ids, distances = clustering.nearest(x, codes)
            ref, d = vq(x.astype(float), codes.astype(float))
            np.testing.assert_array_equal(ids, ref)
            np.testing.assert_allclose(distances, d, rtol=1e-12, atol=1e-12)
        # The squared-norm formula alone rounds all three distances to zero.
        codes = np.array([[1e10, 3], [1e10, 1], [1e10, 1]])
        ids, distances = clustering.nearest([[1e10, 1], [1e10, 2]], codes)
        np.testing.assert_array_equal(ids, [1, 0])
        np.testing.assert_array_equal(distances, [0, 1])

    def test_chunk_invariance_and_full_vq(self):
        self.s.columns.budget = 0
        for algorithm in ("flowsom", "kmeans"):
            opts = dict(self.opts, algorithm=algorithm, markers=self.features+["DNA-A"])
            reference = clustering.cluster(self.s, opts)
            labels = np.fromfile(self.root/"clusters.u32", "<u4").reshape(-1, 3)
            self.assertEqual(len(labels), 4300)
            with patch.object(clustering, "BLOCK", 277), patch.object(clustering, "gather", wraps=reduction.gather) as calls:
                result = clustering.cluster(self.s, opts)
                fits = [len(c.args[1]) for c in calls.call_args_list if c.args[2] == self.features]
                self.assertEqual(fits[0], 302)
                self.assertEqual(sum(fits[1:]), 4300)
                self.assertLessEqual(max(fits[1:]), 277)
            self.assertEqual(reference, result)
            self.assertEqual(labels.tobytes(), (self.root/"clusters.u32").read_bytes())
            if algorithm == "flowsom":
                model = result["model"]
                x = reduction.gather(self.s, labels[:, :2], self.features)
                x -= model["offset"]
                x /= model["scale"]
                ids, distances = vq(x, np.array(model["codes"]))
                np.testing.assert_array_equal(np.fromfile(self.root/"nodes.u16", "<u2"), ids)
                np.testing.assert_allclose(np.fromfile(self.root/"distance.f32", "<f4"), distances, atol=1e-6)
                np.testing.assert_array_equal(labels[:, 2], np.array(result["nodeGroups"])[ids])
                for j, profile in enumerate(result["profiles"]):
                    group = x[labels[:, 2] == j]
                    np.testing.assert_array_equal(profile, group.mean(0, dtype=float) if len(group) else np.zeros(4))

    def test_pipeline_order_failure_and_retry(self):
        # Exercise several full blocks and an uneven tail in both tubes.
        doc = json.loads(create(self.root/"pipelined", (21001, 19005)).read_text())
        s = Session(self.root)
        s.evaluate(doc)
        caller = get_ident()
        def fit(progress=None):
            result = clustering.cluster(s, dict(self.opts, stability=False), progress=progress)
            return result, [(self.root/f).read_bytes() for f in ("clusters.u32","nodes.u16","distance.f32")]
        expected = fit()
        events = []
        def report(stage, *args, **kwargs):
            self.assertEqual(get_ident(),caller)
            if stage == "assign":
                events.append(args[0])
        def fail_next(session, keys, *args, **kwargs):
            if keys[0,1] == 5000 and get_ident() != caller:
                raise AnalysisError("prefetch failed")
            return reduction.gather(session,keys,*args,**kwargs)
        with patch.object(clustering,"BLOCK",5000), patch.object(clustering,"worker_budget",return_value=2):
            with patch.object(clustering,"gather",side_effect=fail_next), self.assertRaisesRegex(AnalysisError,"prefetch failed"):
                fit(report)
            self.assertEqual(events,[0,5000])
            events.clear()
            self.assertEqual(fit(report),expected)
        self.assertEqual(events,[0,5000,10000,15000,20000,21001,26001,31001,36001,40006])

    def test_exact_phenotype_interpolation(self):
        keys, _ = reduction.select_rows(self.s, dict(self.opts, perTube=152))
        labels = np.arange(len(keys)) % 3
        for transform in ("linear", "asinh", "wide", "logicle"):
            values = reduction.gather(self.s, keys, self.features, transform=transform)
            low, high = np.quantile(values, [.01, .99], axis=0)
            with patch.object(clustering, "BLOCK", 100):
                heat = clustering.marker_percentiles(self.s, keys, labels, self.features, 4, transform)
            for j in range(3):
                median = np.median(values[labels == j], axis=0)
                np.testing.assert_array_equal(heat[j], np.clip((median-low)/(high-low), 0, 1))
            self.assertEqual(heat[3], [])
        keys[100] = keys[99]
        with patch.object(clustering, "BLOCK", 100), self.assertRaises(AnalysisError):
            clustering.marker_medians(self.s, keys, labels, self.features, 4)


class ParallelMarkerTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.doc = json.loads(create(root/"tubes", (62001, 71000)).read_text())
        self.doc["gates"][0]["bounds"] = [0, 85000, 0, 120000]
        self.s = Session(root)
        self.s.execute("render", self.doc)
        self.names = ["Orange-A", "FSC-A", "Blue-A", "Red-A"]
        self.opts = dict(indices=[0, 1], features=self.names, parent="All", limit=0)

    def test_mixed_rows_empty_group_and_progress(self):
        keys, _ = reduction.select_rows(self.s, dict(self.opts, tubeLimits=[62001, 30000]))
        labels = np.arange(len(keys), dtype=np.uint32) % 3
        args = self.s, keys, labels, self.names, 4
        caller, updates = get_ident(), []

        def report(*args):
            self.assertEqual(get_ident(), caller)
            updates.append(args)

        raw = reduction.gather(self.s, keys, self.names, transform="linear", dtype=float)
        expected = [np.median(raw[labels == j], axis=0).tolist() for j in range(3)] + [[]]
        with patch.object(clustering, "worker_budget", return_value=3), \
                patch.object(clustering, "BLOCK", 35000), \
                patch.object(clustering, "row_blocks", wraps=reduction.row_blocks) as checks:
            medians, heat = clustering._phenotypes(*args, "logicle", report)
            self.assertEqual(checks.call_count, 3)
        self.assertEqual(updates, [("medians", i, 4) for i in range(5)])
        self.assertEqual(medians, expected)
        self.assertEqual(heat[3], [])
        with patch.object(clustering, "worker_budget", return_value=1):
            self.assertEqual(clustering._phenotypes(*args, "logicle"), (medians, heat))
        self.assertEqual(clustering.marker_medians(*args), expected)
        keys[100] = keys[99]
        with self.assertRaises(AnalysisError):
            clustering.marker_medians(*args)

    def test_failure_and_cancel_do_not_publish_completion_or_corrupt_retry(self):
        keys, _ = reduction.select_rows(self.s, self.opts)
        args = self.s, keys, np.arange(len(keys)) % 4, self.names, 4
        expected = clustering.marker_medians(*args)
        updates = []

        def cancel(stage, done, total):
            updates.append(done)
            if done == 1:
                raise InterruptedError

        with patch.object(clustering, "worker_budget", return_value=2):
            with self.assertRaises(InterruptedError):
                clustering.marker_medians(*args, progress=cancel)
            self.assertEqual(updates, [0, 1])
            with patch.object(clustering, "read_column", side_effect=AnalysisError("failed")), \
                    self.assertRaises(AnalysisError):
                clustering.marker_medians(*args, progress=cancel)
            self.assertEqual(updates, [0, 1, 0])
            self.assertEqual(expected, clustering.marker_medians(*args))

    def test_stats_all_and_partial_gates_match_serial_and_reuse_cache(self):
        opts = dict(self.opts, allGates=True)
        scales = dict(self.doc["scales"], **{"Orange-A": "wide"})
        with patch.object(statistics, "worker_budget", return_value=1):
            expected = statistics.summarize(self.s, opts, scales)
        for cache in self.s.stat_cache:
            cache.clear()
        with patch.object(statistics, "worker_budget", return_value=3):
            actual = statistics.summarize(self.s, opts, scales)
        self.assertEqual(actual, expected)
        for row in actual["rows"]:
            i = row["index"]
            sample = self.s.prepared[i]
            mask = self.s.masks[i][row["gate"]]
            for j, name in enumerate(self.names):
                values = sample.corrected[mask, sample.sample.detectors.index(name)]
                self.assertEqual(row["medians"][j], np.median(values))
                self.assertEqual(row["metrics"][j]["p75"], np.percentile(values, 75))
        with patch.object(statistics, "channel_stats", side_effect=AssertionError("cache miss")):
            self.assertEqual(statistics.summarize(self.s, opts, scales), expected)

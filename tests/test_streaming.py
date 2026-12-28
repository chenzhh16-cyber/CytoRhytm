"""Exact row lookup and full-parent clustering, independent of memory/block sizes."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np
from scipy.cluster.vq import vq

from engine import clustering, reduction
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

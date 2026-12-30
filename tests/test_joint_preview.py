"""Cluster + UMAP must use the same inputs as two independent requests."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import reduction
from engine.desktop import Session
from examples.make_workbench import create


class JointPreviewTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        doc = json.loads(create(self.root / "samples", (900, 1250)).read_text())
        self.request = dict(protocol=2, project=doc)
        self.cluster = dict(kind="clusters", algorithm="flowsom", side=4, k=3, epochs=2,
                            features=["Blue-A", "Green-A", "Red-A"], parent="All",
                            indices=[0, 1], seed=17, limit=100)
        self.fit = dict(indices=[0, 1], parent="All", limit=640, seed=43,
                        features=["Red-A", "Blue-A"], epochs=10)

    def inputs(self, session, opts, expect_gather):
        with patch.object(reduction, "gather", wraps=reduction.gather) as gather, \
             patch.object(reduction, "embed", side_effect=lambda x, **kw: (x[:, :2], 0.0)):
            session.dispatch(dict(self.request, command="umap", options=opts))
            self.assertEqual(gather.call_count, int(expect_gather))
        return ((self.root/"keys.u32").read_bytes(), (self.root/"umap.f32").read_bytes())

    def test_raw_values_before_independent_standardization(self):
        for n, parent, quotas in [(100, "All", None), (0, "Region A", [80, 70]),
                                  (100, "All", [0, 1024])]:
            with self.subTest(n=n, parent=parent), patch("engine.clustering.BLOCK", 256):
                opts = dict(self.fit, parent=parent, tubeLimits=quotas)
                cluster = dict(self.cluster, limit=n, parent=parent)
                report = dict(self.request, command="report", analysis=cluster)
                baseline = Session(self.root)
                expected = baseline.dispatch(report)
                labels = (self.root/"clusters.u32").read_bytes()
                regular = self.inputs(baseline, opts, True)
                joint = Session(self.root)
                self.assertEqual(joint.dispatch(dict(report, options=opts)), expected)
                self.assertEqual((self.root/"clusters.u32").read_bytes(), labels)
                self.assertIn("pending", joint.umap_cache)
                self.assertEqual(self.inputs(joint, opts, False), regular)
                self.assertEqual(self.inputs(joint, opts, False), regular)

    def test_mismatched_inputs_and_budget(self):
        for changes in [dict(transform="asinh"), dict(features=["Blue-A", "Orange-A"]),
                        dict(parent="Region A"), dict(indices=[1])]:
            session = Session(self.root)
            opts = dict(self.fit, **changes)
            session.dispatch(dict(self.request, command="report", analysis=self.cluster, options=opts))
            self.assertFalse(session.umap_cache)
        session = Session(self.root)
        session.dispatch(dict(self.request, command="report", analysis=self.cluster, options=self.fit))
        self.assertIn("pending", session.umap_cache)
        self.inputs(session, dict(self.fit, seed=47), True)
        self.assertNotIn("pending", session.umap_cache)
        with patch("engine.cache.ram", return_value=1 << 20):
            view = session.analysis_view(self.request["project"], [0, 1], "All")
            self.assertIsNone(reduction.JointPreview.prepare(view, self.cluster, self.fit, {}))

    def test_incomplete_capture_does_not_publish(self):
        rows = np.array([[0, 1], [0, 4]], dtype="<u4")
        preview = reduction.JointPreview("key", rows, 5, [0, 1])
        preview.collect(rows[:1], np.ones((1, 2), dtype="<f4"))
        cache = {}
        preview.publish(cache)
        self.assertFalse(cache)

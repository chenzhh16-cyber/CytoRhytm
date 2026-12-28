"""Packed parent reuse and exact serial/parallel equivalence."""
from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import get_ident
import unittest
from unittest.mock import patch

import numpy as np

from engine import gates, reduction
from engine.desktop import Session
from engine.fcs import AnalysisError
from examples.make_workbench import create


class ParallelGatingTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.doc = json.loads(create(self.root / "data", (23001, 26003), with_time=True).read_text())
        self.doc["gates"].extend([
            dict(id="markers", parent="Region A", kind="rectangle", x="Blue-A", y="Red-A",
                 bounds=[-.2, .8, -.1, .75]),
            dict(id="sibling", parent="Region A", kind="rangeX", x="Green-A", y="Red-A",
                 bounds=[-.3, .35])])
        self.session = Session(self.root)
        self.session.evaluate(self.doc)

    def test_subset_fit_preserves_panel_and_uses_packed_parent(self):
        session = self.session
        masks, columns = session.masks, session.columns
        opts = dict(indices=[1], parent="markers", limit=500, features=["Blue-A", "Red-A"])
        keys, _ = reduction.select_rows(session, opts)
        self.doc["gates"][-1]["bounds"][0] += .05
        with patch.object(session, "compute", side_effect=AssertionError("unexpected gating")), \
             patch("engine.reduction.embed", side_effect=lambda v, **kw: (v[:, :2], 0.)):
            session.dispatch(dict(protocol=2, project=self.doc, command="umap", options=opts))
            self.assertIs(session.masks, masks)
            self.assertIs(session.columns, columns)
            self.assertEqual((self.root / "keys.u32").read_bytes(), keys.tobytes())
            view = session.analysis_view(self.doc, [1], "markers")
            self.assertIsNone(view.masks[0])
            self.assertIs(view.masks[1].records["markers"], masks[1].records["markers"])
            self.assertEqual(view.slots, {1: 1})

    def test_deferred_change_refreshes_only_missing_lineage(self):
        session = self.session
        sibling = session.masks[1].records["sibling"]
        self.doc["gates"][1]["bounds"][1] -= .3
        session.evaluate(self.doc, deferred=set())
        active = session.masks[0]
        with patch("engine.gates._inside", wraps=gates._inside) as inside:
            view = session.analysis_view(self.doc, [0, 1], "markers")
            self.assertIs(view.masks[0], active)
            session.evaluate(self.doc)
            self.assertEqual([call.args[0]["id"] for call in inside.call_args_list], ["markers"])
        self.assertIs(session.masks[1].records["sibling"], sibling)
        expected = gates.populations(session.prepared[1], session.rules[1])
        np.testing.assert_array_equal(view.masks[1]["markers"], expected["markers"])

    def test_override_cleaning_and_source_validation(self):
        session = self.session
        sha = self.doc["fingerprints"][1]
        local = deepcopy(self.doc["gates"])
        self.doc["tubeGates"] = {sha: dict(gates=local)}
        local[0]["bounds"][1] -= 15000
        self.doc["exclusions"] = {sha: dict(channel="Time", intervals=[[0., 2.]])}
        view = session.analysis_view(self.doc, [1], "markers")
        reference = Session(self.root)
        reference.evaluate(self.doc, worker_limit=1)
        np.testing.assert_array_equal(view.masks[1]["markers"], reference.masks[1]["markers"])
        self.doc["fingerprints"][1] = "0" * 64
        with self.assertRaises(AnalysisError):
            session.analysis_view(self.doc, [1], "markers")

    def test_parallel_columns_match_serial_and_report_on_caller(self):
        session = self.session
        serial = Session(self.root)
        serial.evaluate(self.doc, worker_limit=1)
        for actual, expected in zip(session.masks, serial.masks):
            for name in expected:
                self.assertEqual(actual.records[name].bits.tobytes(), expected.records[name].bits.tobytes())
        names = ["Blue-A", "Red-A", "FSC-A", "Violet-A", "Blue-A"]
        for limit in (12000, 0):
            keys, _ = reduction.select_rows(session, dict(indices=[0, 1], parent="All", limit=limit))
            with patch("engine.cache.os.cpu_count", return_value=1):
                expected = reduction.gather(serial, keys, names, "markers", dtype=float)
            events = []
            def progress(stage, done, total):
                self.assertEqual(get_ident(), caller)
                events.append((stage, done, total))
            caller = get_ident()
            with patch("engine.cache.os.cpu_count", return_value=8):
                actual = reduction.gather(session, keys, names, "markers", dtype=float, progress=progress)
            self.assertEqual(events[-1], ("features", 10, 10))
            self.assertEqual(actual.tobytes(), expected.tobytes())

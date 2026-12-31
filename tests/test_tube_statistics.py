"""Paired checks for streaming batch statistics against the ordinary column path."""
import json
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import enumerate as threads
import unittest
from unittest.mock import patch

import numpy as np

from engine import fcs, statistics as stats
from engine.desktop import Session
from examples.make_workbench import create


class TubeStatisticsTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.object(fcs, "LAZY_BYTES", 1))
        self.doc = json.loads(create(self.root/"inputs", (50001, 52346), with_time=True).read_text())
        self.opts = dict(kind="statistics", indices=[0, 1], parent="All",
                         features=["Red-A", "Blue-A", "DNA-A", "Green-A"],
                         methods=["count", "mean", "median", "sd"])
        self.worker = Session(self.root)
        self.reference = Session(self.root)

    def report(self, session, **changes):
        return session.dispatch(dict(command="report", protocol=2, project=self.doc,
                                     background=session is self.worker, analysis=dict(self.opts, **changes)))

    def compare(self, **changes):
        expected = self.report(self.reference, **changes)
        actual = self.report(self.worker, **changes)
        # Canonical JSON also distinguishes -0.0 from 0.0.
        self.assertEqual(json.dumps(actual, sort_keys=True, allow_nan=False),
                         json.dumps(expected, sort_keys=True, allow_nan=False))
        return actual

    def test_permuted_channels_exact_extrema_and_scalar_reuse(self):
        methods = sorted((stats.INTENSITY - stats._GRAPH) | stats.FREQUENCY | stats.OVERLAP)
        options = dict(reference="Region A", additionalReferences=["All"], methods=methods, percentile=27.3)
        self.doc["scales"]["Red-A"] = "log10"
        self.worker.evaluate(self.doc)
        before = [list(p.corrected._columns) for p in self.worker.prepared]
        with patch.object(stats, "_stage_rows", wraps=stats._stage_rows) as read:
            self.compare(**options)
            self.assertEqual([c.args[0].shape[0] for c in read.call_args_list], [50001, 52346])
        self.assertEqual(before, [list(p.corrected._columns) for p in self.worker.prepared])
        self.assertEqual(self.worker.extrema, self.reference.extrema)
        with patch.object(stats, "_stage_rows", side_effect=AssertionError), \
                patch.object(stats, "channel_stats", side_effect=AssertionError):
            self.compare(**options)
            self.compare(features=self.opts["features"][::-1], methods=["sd", "p75"])
        self.compare(**dict(options, percentile=0))
        self.compare(**dict(options, percentile=100))
        self.compare(methods=["graphGeoMean", "mode", "sd"])
        self.doc["scales"]["Red-A"] = "wide"
        self.compare(methods=["mode", "percentile", "cv"])

    def test_partial_hits_and_input_reorder(self):
        self.compare(features=["Red-A"])
        with patch.object(stats, "_stage_rows", wraps=stats._stage_rows) as read:
            self.compare()
            self.assertEqual(read.call_count, 2)
        for key in ("paths", "fingerprints"):
            self.doc[key].reverse()
        self.reference = Session(self.root)
        self.compare()
        self.compare(indices=[1])

    def test_filtered_tube_missing_and_empty_gates(self):
        self.compare()
        a, b = self.doc["fingerprints"]
        self.doc["exclusions"] = {a: dict(channel="Time", intervals=[[0., 10.]])}
        self.doc["gates"].append(dict(kind="rangeX", id="empty", parent="Region A",
                                      x="FSC-A", y="SSC-A", bounds=[1e8, 1e9]))
        self.doc["tubeGates"] = {b: dict(gates=self.doc["gates"][:1])}
        self.reference = Session(self.root)
        with patch.object(stats, "_stage_rows", side_effect=AssertionError):
            self.assertLess(self.compare()["rows"][0]["count"], 50001)
            rows = self.compare(allGates=True, reference="Region A", additionalReferences=["empty"])["rows"]
            self.assertEqual([(r["missing"], r["count"]) for r in rows if r["gate"] == "empty"],
                             [(False, 0), (True, 0)])
            self.compare(parent="Region A")
            self.doc["exclusions"][a]["intervals"] = [[0., 999.]]
            self.assertEqual(self.compare()["rows"][0]["count"], 0)

    def test_scaled_compensated_and_graph_fallbacks(self):
        with patch.object(stats, "_stage_rows", side_effect=AssertionError):
            self.compare(features=["Blue-A", "Time", "Red-A"])
            self.compare(methods=["mode", "graphGeoMean"])
            self.doc["wspMatrices"] = {sha: dict(detectors=["Red-A", "Blue-A"],
                                                   matrix=[[1, .01], [.05, 1]])
                                       for sha in self.doc["fingerprints"]}
            self.compare()
            self.assertTrue(all(p.compensation["applied"] for p in self.worker.prepared))

    def test_budget_and_staging_allocation_fallback(self):
        with patch.object(stats, "ram", return_value=32 << 20), \
                patch.object(stats, "_stage_rows", side_effect=AssertionError):
            self.compare()
        self.worker = Session(self.root)
        with patch.object(stats, "_stage_rows", return_value=None) as read:
            self.compare()
            self.assertEqual(read.call_count, 2)
        with patch.object(np, "array", side_effect=MemoryError):
            self.assertIsNone(stats._stage_rows(np.empty(0)))

    def test_failed_or_cancelled_workers_join_before_retry(self):
        for function, error in [("_stage_rows", OSError), ("channel_stats", InterruptedError)]:
            with patch.object(stats, function, side_effect=error), self.assertRaises(error):
                self.report(self.worker)
            self.assertFalse(any(self.worker.extrema))
            self.assertFalse(any(self.worker.stat_cache))
            self.assertFalse(any(t.name.startswith("stats") for t in threads()))
        self.compare()

    def test_no_interactive_cache_eviction(self):
        self.worker.execute("render", self.doc)
        keys = list(self.worker.columns.entries)
        data = [list(p.corrected._columns) for p in self.worker.prepared]
        self.compare()
        self.assertEqual(list(self.worker.columns.entries), keys)
        self.assertEqual(data, [list(p.corrected._columns) for p in self.worker.prepared])

    def test_batch_release_is_limited_to_inactive_unrendered_tubes(self):
        self.worker.evaluate(self.doc)
        active, other = [p.corrected for p in self.worker.prepared]
        self.assertTrue(active._columns and other._columns)
        original = self.worker.key
        # Simulate a large source file without allocating several GiB.
        large = tuple((*k[:3], 2 << 30, *k[4:]) for k in original)
        self.worker.key = large
        with patch("engine.desktop.source_key", side_effect=dict(zip(map(Path, self.doc["paths"]), large)).__getitem__):
            self.report(self.worker)
            self.assertTrue(active._columns)
            self.assertFalse(other._columns)
            self.assertTrue(all(k[0] == 0 for k in self.worker.columns.entries))
            self.worker.execute("render", dict(self.doc, selected=1))
            self.assertTrue(other._columns)
            before = list(other._columns)
            self.report(self.worker)
            self.assertEqual(before, list(other._columns))

    @unittest.skipUnless(sys.platform == "darwin", "macOS workspace scheduling")
    def test_frame_priority_bounded_and_released_on_error(self):
        from engine import cache
        self.worker.gate_store = self.root
        self.worker.execute("render", self.doc)
        def interrupted(*args, **kwargs):
            with patch.object(cache, "sleep") as delay, \
                    patch.object(cache, "monotonic", side_effect=[0, .01, .4]):
                cache.yield_to_render(self.root, 80 << 20)
                delay.assert_called_once_with(.01)
            raise InterruptedError
        with patch.object(self.worker, "large_workspace", return_value=self.root), \
                patch.object(self.worker, "execute", side_effect=interrupted):
            with self.assertRaises(InterruptedError):
                self.worker.dispatch(dict(command="render", protocol=2, project=self.doc))
        with patch.object(cache, "sleep", side_effect=AssertionError):
            cache.yield_to_render(self.root, 80 << 20)
            cache.yield_to_render(self.root/"missing", 80 << 20)
            self.compare()

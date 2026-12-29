"""Exact multi-marker ranks and isolation from interactive tube caches."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import clustering, desktop, fcs, marker_ranks, reduction, statistics
from examples.make_workbench import create


class MarkerRanksTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.doc = json.loads(create(self.root / "samples", (23214, 31765), with_time=True).read_text())
        self.session = desktop.Session(self.root)
        self.enterContext(patch.object(fcs, "LAZY_BYTES", 1))
        self.enterContext(patch.object(marker_ranks, "MIN_ROWS", 1))
        self.session.execute("render", self.doc)
        self.names = list(reversed(self.session.panel.detectors))
        self.opts = dict(indices=[0, 1], features=self.names, parent="All", limit=0)
        self.keys, _ = reduction.select_rows(self.session, dict(self.opts, tubeLimits=[23214, 21901]))
        self.labels = np.arange(len(self.keys), dtype=np.uint32) % 5
        self.labels[:3] = [5, 6, 6]

    @unittest.skipUnless(marker_ranks._kernel(), "build with bash macos/build-som.sh")
    def test_sparse_permuted_scaled_tails_and_saved_assignments(self):
        args = self.session, self.keys, self.labels, self.names, 8
        # Exercise a mixed path with scaled Time, a singleton, an even pair
        # and an empty group. Force transitions within and between tubes.
        with patch.object(clustering, "BLOCK", 7171):
            for transform in (None, "linear", "asinh", "logicle", "wide"):
                with patch.object(marker_ranks, "_kernel", return_value=None):
                    expected = clustering._phenotypes(*args, transform)
                with patch.object(clustering, "_scratch_column", wraps=clustering._scratch_column) as alloc:
                    result = clustering._phenotypes(*args, transform)
                    self.assertEqual([c.args[1] for c in alloc.call_args_list], [np.float64])
                self.assertEqual(result, expected)
        np.column_stack((self.keys, self.labels)).astype("<u4").tofile(self.root/"assignments.u32")
        saved = clustering.saved_medians(self.session, dict(self.opts, k=8, transform="wide"), include_heat=True)
        self.assertEqual((saved["markerMedians"], saved["heat"]), expected)

    @unittest.skipUnless(marker_ranks._kernel(), "build with bash macos/build-som.sh")
    def test_exact_bits_empty_groups_cancel_and_retry(self):
        names = self.names[1:]
        for tube in self.session.prepared:
            data = tube.corrected
            source = data._source.copy()
            # Include adjacent floats, identical values, signed values crossing
            # zero, subnormals, repeated integers and a large isolated outlier.
            for j, name in enumerate(names):
                col = source[:, tube.sample.detectors.index(name)]
                if j == 0:
                    col[:] = 1
                    col[2] = np.nextafter(np.float32(1), np.float32(2))
                elif j == 1:
                    col[:] = np.arange(len(col)) % 3 - 1
                elif j == 2:
                    col[:] = np.nextafter(np.float32(0), np.float32(-1))
                    col[0] = 1e30
            source.setflags(write=False)
            data._source = data._marker_source = source
        args = self.session, self.keys, self.labels, names, 8
        with patch.object(marker_ranks, "ram", return_value=1024):
            expected = clustering._phenotypes(*args, "linear")
        def cancel(stage, done, total):
            if done == 2:
                raise InterruptedError
        with patch.object(clustering, "_scratch_column", side_effect=AssertionError("scalar path")):
            with self.assertRaises(InterruptedError):
                clustering._phenotypes(*args, "linear", cancel)
            result = clustering._phenotypes(*args, "linear")
        self.assertEqual(result, expected)
        self.assertEqual(result[0][6][0], 1 + 2**-24)
        self.assertEqual(result[0][7], [])

    def test_statistics_and_full_block_reads_keep_display_columns(self):
        s = self.session
        for i in (1, 0):
            s.execute("render", dict(self.doc, selected=i))
        hot = [dict(t.corrected._columns) for t in s.prepared]
        axes = dict(s.columns.entries)
        stats = statistics.summarize(s, self.opts, self.doc["scales"])
        all_keys, _ = reduction.select_rows(s, self.opts)
        reduction.gather(s, all_keys, self.names)
        self.assertEqual(s.columns.entries.keys(), axes.keys())
        for i, tube in enumerate(s.prepared):
            self.assertEqual(hot[i].keys(), tube.corrected._columns.keys())
            for j, col in hot[i].items():
                self.assertIs(tube.corrected._columns[j], col)
            values = tube.corrected[:, [tube.sample.detectors.index(m) for m in self.names]]
            np.testing.assert_array_equal(stats["rows"][i]["medians"], np.median(values, axis=0))
        for i in (1, 0):
            frame = s.execute("render", dict(self.doc, selected=i))
            self.assertEqual(frame["count"], len(s.prepared[i].corrected))

    def test_primary_and_limited_probe_avoid_range_rescan(self):
        reference = self.session.execute("render", self.doc)
        for budget in (0, 2*2*8192*8):
            with patch.object(desktop, "SHARED_PANEL_BYTES", 1), patch.object(desktop, "AXIS_PROBE_BYTES", budget):
                s = desktop.Session(self.root, gate_store=self.root)
                frame = s.execute("render", self.doc)
                self.assertEqual(frame["axes"], reference["axes"])
                for tube in s.prepared:
                    self.assertIsNotNone(tube.corrected.bounds)
                    self.assertIsNone(tube.corrected.probe)
                    self.assertEqual(len(tube.corrected.axis_samples), 2 if budget else 0)

    def test_async_output_and_cross_tube_prefetch_match_serial(self):
        opts = dict(self.opts, algorithm="flowsom", perTube=300, k=4, side=5, epochs=2)
        def fit(transform):
            report = clustering.cluster(self.session, dict(opts, transform=transform))
            files = ("clusters.u32", "nodes.u16", "distance.f32")
            return report, [(self.root / name).read_bytes() for name in files]
        with patch.object(clustering, "BLOCK", 12000):
            for transform in ("asinh", "linear", "logicle"):
                with patch.object(clustering, "worker_budget", return_value=1):
                    reference = fit(transform)
                with patch.object(clustering, "worker_budget", return_value=3), \
                        patch.object(clustering, "ASYNC_WRITE_ROWS", 1):
                    self.assertEqual(fit(transform), reference)

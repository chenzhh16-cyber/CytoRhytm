"""Synthetic parity checks for assignment, packed gates and scalar reuse."""
import base64
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import cleaning, clustering, differential, fcs, gates, marker_ranks, reduction, som, statistics
from engine.desktop import Session
from examples.make_workbench import create
from tests.test_clustering_mlx import ARRAYS


class NumericTests(unittest.TestCase):
    def test_label_only_rechecks_and_double_distances(self):
        rng = np.random.default_rng(321)
        x = rng.standard_normal((6201, 29), dtype=np.float32)
        codes = rng.normal(size=(11, 29))
        codes[:3] = 0
        codes[0, 0] = 1e-11
        x[0] = 0
        for search in (clustering._nearest_cpu, lambda *a, **kw: clustering._nearest_metal(ARRAYS, *a, **kw)):
            ids, distances = search(x, codes)
            self.assertEqual(ids[0], 1)
            delta = x.astype(float) - codes[ids]
            np.testing.assert_array_equal(distances, np.sqrt(np.einsum("ij,ij->i", delta, delta)))
            with patch.object(np, "sqrt", side_effect=AssertionError("unused distance")):
                labels, absent = search(x, codes, return_distances=False)
            np.testing.assert_array_equal(labels, ids)
            self.assertIsNone(absent)

    def test_histogram_exact_float_edges_and_fallback(self):
        for bounds in ((-5.9, 9.1), (1., 1.0000001), (-3e-245, 2e-245)):
            edges = np.linspace(*bounds, 1025)
            x = np.tile(np.r_[edges, np.nextafter(edges, -np.inf),
                              np.nextafter(edges, np.inf), -np.inf, np.nan, np.inf], 2)
            expected = np.histogram(x, 1024, bounds)[0]
            np.testing.assert_array_equal(som.histogram(x, 1024, bounds), expected)
            with patch.object(som, "_histogram_kernel", return_value=None):
                np.testing.assert_array_equal(som.histogram(x, 1024, bounds), expected)

    def test_one_partition_preserves_median_and_linear_quantiles(self):
        rng = np.random.default_rng(41)
        for n in (256, 257, 10001):
            x = rng.normal(size=n)
            x.setflags(write=False)
            for p in (0, 33.1, 50, 100):
                median, ranks = statistics._ranks(x, p)
                self.assertEqual(median, np.median(x))
                np.testing.assert_array_equal(ranks, np.percentile(x, [15.87, 25, 75, 84.13, p]))
        # Interpolating between opposite signs can round differently from mean.
        x = np.repeat([-1e16, 1.], 128)
        self.assertNotEqual(np.median(x), np.percentile(x, 50))
        self.assertEqual(statistics._ranks(x, 50)[0], np.median(x))


class ReuseTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.doc = json.loads(create(self.directory/"demo", (8201, 6912), with_time=True).read_text())
        self.enterContext(patch.object(fcs, "LAZY_BYTES", 1))
        self.s = Session(self.directory)
        self.s.evaluate(self.doc)
        self.names = list(self.s.panel.detectors)
        self.opts = dict(indices=[0, 1], parent="All", features=["Blue-A", "Red-A"])

    def test_stability_only_first_som_assignment_uses_distances(self):
        for method in ("flowsom", "kmeans"):
            opts = dict(self.opts, algorithm=method, k=3, side=4, epochs=2, perTube=200, stability=True)
            with patch.object(clustering, "nearest", wraps=clustering.nearest) as assign:
                report = clustering.cluster(self.s, opts)
            self.assertEqual([c.kwargs["return_distances"] for c in assign.call_args_list],
                             [method == "flowsom", False, False] * 2)
            self.assertEqual(len(report["agreement"]), 2)
            self.assertEqual(report["training"], 400)

    def test_preview_collects_unscaled_rows_across_prefetch_boundaries(self):
        fit = dict(self.opts, limit=530, seed=81, features=self.opts["features"][::-1])
        keys, total = reduction.select_rows(self.s, fit)
        expected = reduction.gather(self.s, keys, fit["features"])
        for per_tube in (200, 0):
            opts = dict(self.opts, algorithm="kmeans", k=3, epochs=2, perTube=per_tube)
            cache = {}
            preview = reduction.JointPreview.prepare(self.s, opts, fit, cache)
            with patch.object(clustering, "BLOCK", 1024), patch.object(clustering, "worker_budget", return_value=2):
                clustering.cluster(self.s, opts, upcoming=preview)
            preview.publish(cache)
            actual_keys, actual_total, values = cache["pending"]
            self.assertEqual(total, actual_total)
            np.testing.assert_array_equal(keys, actual_keys)
            np.testing.assert_array_equal(expected, values)

    def test_sorted_clock_skips_sort_and_restart_is_stable(self):
        x = np.arange(len(self.s.prepared[0].corrected)) // 2
        for clock, reversed_time in ((x, False), (np.roll(x, 15), True)):
            with patch.object(cleaning, "acquisition", return_value=(clock, "Time", "s")), \
                    patch.object(np, "argsort", wraps=np.argsort) as sort:
                profile = cleaning.profile(self.s, self.doc, "FSC-A")
            self.assertEqual(profile["reversed"], reversed_time)
            if reversed_time:
                sort.assert_called_once_with(clock, kind="stable")
            else:
                sort.assert_not_called()
            np.testing.assert_array_equal(np.fromfile(self.directory/"acquisition.f64", "<f8"), x)

    def test_range_gate_decodes_only_its_active_axis(self):
        prepared = self.s.prepared[0]
        for kind, axis in (("rangeX", "Blue-A"), ("rangeY", "Red-A")):
            rule = dict(kind=kind, id="Range", x="Blue-A", y="Red-A", bounds=[-2, 50])
            with patch.object(gates, "gate_column", wraps=gates.gate_column) as read:
                result = gates.populations(prepared, [rule], packed=True)
                self.assertEqual([call.args[1] for call in read.call_args_list], [axis])
            x = prepared.corrected[:, prepared.sample.detectors.index(axis)]
            np.testing.assert_array_equal(result["Range"], (x >= -2) & (x <= 50))
            other = rule["y" if kind == "rangeX" else "x"]
            with self.assertRaises(fcs.AnalysisError):
                gates.populations(prepared, [dict(rule, axis_transforms={other: {"kind": "unknown"}})])

    def test_intersect_frozen_gate_without_unpacking(self):
        prepared = self.s.prepared[0]
        n = len(prepared.corrected)
        chosen = np.arange(n) % 3 == 1
        packed = np.packbits(chosen, bitorder="little")
        sha = prepared.sample.fingerprint
        gate = dict(id="Frozen", kind="membership", x="FSC-A", y="SSC-A",
                    members={sha: base64.b64encode(packed).decode()})
        exclusion = dict(channel="Time", intervals=[[1., 2.]])
        with patch.object(np, "unpackbits", side_effect=AssertionError):
            masks = gates.populations(prepared, [gate], packed=True, exclusion=exclusion)
        expected = chosen & cleaning.retained(prepared, exclusion)
        np.testing.assert_array_equal(masks["Frozen"], expected)
        self.assertFalse(masks.records["Frozen"].bits.flags.writeable)
        self.assertEqual(masks.records["Frozen"].count, expected.sum())
        packed[-1] |= 128
        gate["members"][sha] = base64.b64encode(packed).decode()
        with self.assertRaises(fcs.AnalysisError):
            gates.populations(prepared, [gate], packed=True)

    def test_channel_cache_reference_methods_and_axis_invalidation(self):
        opts = dict(self.opts, allGates=True)
        statistics.summarize(self.s, opts, {})
        opts.update(features=["Red-A", "Blue-A"], reference="Region A", methods=["p25", "cv", "pctTarget"])
        with patch.object(statistics, "channel_stats", side_effect=AssertionError):
            warm = statistics.summarize(self.s, opts, {})
        opts.update(methods=["mode", "median", "percentile", "mad"], percentile=4.2)
        scales = {"Red-A": "wide"}
        with patch.object(statistics, "_ranks", side_effect=AssertionError), \
                patch.object(statistics, "histogram", wraps=som.histogram) as histogram:
            changed = statistics.summarize(self.s, opts, scales)
            self.assertEqual(histogram.call_count, 4)
        for cache in self.s.stat_cache:
            cache.clear()
        with patch.object(statistics, "ram", return_value=1):
            self.assertEqual(changed, statistics.summarize(self.s, opts, scales))
            self.assertEqual(warm, statistics.summarize(self.s, dict(opts, methods=["p25", "cv", "pctTarget"]), {}))

    def test_differential_exact_ranks_relabel_and_validate_warm_inputs(self):
        labels, tubes = [], []
        for i, masks in enumerate(self.s.masks):
            rows = np.flatnonzero(masks["Region A"])
            groups = np.arange(len(rows)) % 2
            labels.extend((i, row, g) for row, g in zip(rows, groups))
            tubes.append(dict(index=i, sha=self.doc["fingerprints"][i], arm=i+1, replicate=str(i),
                              sizes=np.bincount(groups, minlength=3).tolist()))
        path = self.directory/"tool-labels.bin"
        triples = np.asarray(labels, dtype="<u4")
        triples.tofile(path)
        opts = dict(parent="Region A", k=3, markers=self.names, minimum=2, tubes=tubes,
                    adjusted=False, confirmed=True)
        def run():
            return differential.run(self.s, self.doc, opts)
        expected = run()
        for cache in self.s.stat_cache:
            cache.clear()
        with patch.object(marker_ranks, "MIN_ROWS", 1), patch.object(differential, "_BLOCK", 1024), \
                patch.object(differential, "_medians", wraps=differential._medians) as scalar:
            self.assertEqual(run(), expected)
            if marker_ranks._kernel():
                self.assertEqual([c.args[-1] for c in scalar.call_args_list], [["Time"], ["Time"]])
            # The spy retains row views into the label file. Release them before
            # replacing its contents, which Windows forbids while mapped.
            scalar.reset_mock()
        with patch.object(differential, "_medians", side_effect=AssertionError):
            differential.run(self.s, self.doc, dict(opts, markers=self.names[:1], minimum=3))
            self.assertEqual(run(), expected)
        triples[:2, 2] = [1, 0]
        triples.tofile(path)
        with patch.object(differential, "_medians", wraps=differential._medians) as scalar:
            self.assertNotEqual(run(), expected)
            self.assertEqual(scalar.call_count, 1)
            scalar.reset_mock()
        triples[0, 1] = triples[1, 1]
        triples.tofile(path)
        with self.assertRaises(fcs.AnalysisError):
            run()

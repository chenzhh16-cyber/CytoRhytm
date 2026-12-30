"""Opt in to real hardware with CYTORHYTM_TEST_METAL_NEIGHBORS=1."""
import os
import unittest

import numpy as np

from engine import metal_neighbors as knn


class NeighborTests(unittest.TestCase):
    def test_eligibility(self):
        for shape, k in [((20001, 2), 12), ((250000, 44), 15), ((1000000, 64), 24)]:
            self.assertTrue(knn.supported(shape, k))
        for shape, k in [((20000, 44), 15), ((1000001, 44), 15), ((250000, 65), 15),
                         ((100000, 29), 11), ((100000, 29), 25)]:
            self.assertFalse(knn.supported(shape, k))

    def test_seeds_have_unique_nonself_neighbors_even_after_redrawing(self):
        for n in (25, 130, 20001):
            g = knn.initial_graph(n, 42)
            np.testing.assert_array_equal(g, knn.initial_graph(n, 42))
            self.assertEqual(g.dtype, np.int32)
            self.assertTrue(g.min() >= 0 and g.max() < n)
            self.assertFalse(np.any(g == np.arange(n)[:, None]))
            self.assertTrue(np.all(np.diff(np.sort(g, axis=1), axis=1) > 0))
        with self.assertRaises(ValueError):
            knn.initial_graph(24, 42)

    def test_duplicate_locations_restore_events_across_blocks(self):
        for groups in (1, 3, 24):
            # Multiple blocks, tied distances, signed zero and small groups.
            values = np.zeros((20003, 2), np.float32)
            values[:groups-1, 0] = np.arange(1, groups)
            values[100::2, 1] = -0.
            ids, dist = knn.search(values, 15, 42)
            self.assertFalse(np.any(ids == np.arange(len(values))[:, None]))
            self.assertTrue(np.all(np.diff(np.sort(ids, axis=1), axis=1) > 0))
            for i in list(range(groups)) + [8191, 8192, 20002]:
                exact = np.linalg.norm(values - values[i], axis=1)
                exact[i] = np.inf
                np.testing.assert_array_equal(dist[i], np.sort(exact)[:15])
                np.testing.assert_array_equal(dist[i], exact[ids[i]])

    @unittest.skipUnless(os.getenv("CYTORHYTM_TEST_METAL_NEIGHBORS") == "1", "Requires Metal")
    def test_odd_dimensions_ties_and_recall(self):
        rng = np.random.default_rng(12)
        for d, k in [(7, 12), (44, 15), (64, 24)]:
            x = rng.standard_normal((20003, d), dtype=np.float32)
            x[:100] = 0
            g, distances = knn.search(x, k, 42)
            self.assertEqual(g.shape, (len(x), k))
            self.assertTrue(g.min() >= 0 and g.max() < len(x))
            self.assertFalse(np.any(g == np.arange(len(x))[:, None]))
            self.assertTrue(np.all(np.diff(np.sort(g, axis=1), axis=1) > 0))
            self.assertTrue(np.all(np.diff(distances, axis=1) >= 0))
            np.testing.assert_array_equal(distances[:100], 0)
            q = rng.choice(np.arange(100, len(x)), size=64, replace=False)
            np.testing.assert_allclose(np.linalg.norm(x[q, None] - x[g[q]], axis=2), distances[q], rtol=2e-6)
            # Zero rows can be tied at the boundary, so check distances.
            hits = []
            for i in q:
                exact = np.linalg.norm(x - x[i], axis=1)
                cutoff = np.partition(exact, k)[k]
                hits.append(np.mean(exact[g[i]] <= cutoff))
            self.assertGreater(np.mean(hits), .80)

    @unittest.skipUnless(os.getenv("CYTORHYTM_TEST_METAL_NEIGHBORS") == "1", "Requires Metal")
    def test_layout_and_progress(self):
        from engine.reduction import embed_metal_research as embed
        x = np.random.default_rng(2).normal(size=(20001, 9)).astype(np.float32)
        x.setflags(write=False)
        events = []
        y, seconds = embed(x, neighbors=15, epochs=15, min_dist=.1, seed=0,
                           progress=lambda *args: events.append(args))
        self.assertTrue(np.isfinite(y).all() and seconds > 0)
        self.assertEqual(y.shape, (len(x), 2))
        self.assertEqual(events[0], ("umapEpochs", 0, 15))
        self.assertEqual(events[-1], ("umapEpochs", 15, 15))

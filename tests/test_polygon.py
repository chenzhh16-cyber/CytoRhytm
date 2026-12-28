"""Compare accelerated gates event by event against the portable implementation."""
import unittest
from unittest.mock import patch

import numpy as np

from engine import gates, polygon
from engine.fcs import AnalysisError


class PolygonTests(unittest.TestCase):
    def test_degenerate_gate_rejected_before_acceleration(self):
        with self.assertRaises(AnalysisError):
            gates._polygon(np.arange(8.), np.arange(8.), [[0, 0], [1, 1], [2, 2]])

    @unittest.skipUnless(polygon.kernel(), "Run bash macos/build-polygon.sh")
    def test_edges_intersections_and_strided_columns(self):
        rng = np.random.default_rng(420)
        cases = [
            [[0, 0], [1, 0], [1, 1], [0, 1], [0, 0]],
            [[0, 0], [4, 4], [4, 0], [0, 4]],
            [[0, 0], [4, 0], [4, 4], [2, 2], [0, 4]],
            [[0, 0], [0, 1], [0, 1], [-1, 1], [-1, 0]],
            rng.normal(size=(150, 2)).tolist(),
            (rng.normal(size=(53, 2)) * [1e-7, 2e4]).tolist(),
        ]
        for points in cases:
            vertices = np.asarray(points, dtype=float)
            edges = (vertices + np.roll(vertices, 1, axis=0)) / 2
            border = np.vstack([vertices, edges])
            events = np.vstack([border, np.nextafter(border, np.inf),
                                np.nextafter(border, -np.inf), rng.normal(size=(24000, 2))])
            x, y = events[::-1, 0], events[::-1, 1]
            with patch('engine.polygon.kernel', return_value=None):
                expected = gates._polygon(x, y, points)
            actual = polygon.contains(x, y, vertices)
            self.assertIsNotNone(actual)
            np.testing.assert_array_equal(expected, actual)
            np.testing.assert_array_equal(expected, gates._polygon(x, y, points))

    @unittest.skipUnless(polygon.kernel(), "Run bash macos/build-polygon.sh")
    def test_fallback_on_unsupported_input(self):
        points = np.array([[0., 0.], [1., 1.], [0., 1.]])
        x = np.arange(5.)
        self.assertIsNone(polygon.contains(x, x.astype('f'), points))
        self.assertIsNone(polygon.contains(x, x * 1e200, points))
        self.assertIsNone(polygon.contains(x, x, np.tile(points, (3000, 1))))
        self.assertEqual(polygon.contains(x[:0], x[:0], points).size, 0)

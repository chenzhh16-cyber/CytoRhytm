"""Clustering accelerator checks, including CPU-only CI and an opt-in PBMC run.

CYTORHYTM_PBMC_FCS=/path/to/B01_tcs3_CD45+CD14-.fcs \
    .cytorhytm/bundle-env/bin/python -m unittest -v tests.test_clustering_mlx
"""
from contextlib import nullcontext
from dataclasses import replace
import os
from pathlib import Path
from statistics import median
import sys
from time import perf_counter
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np
from scipy.cluster.vq import ClusterError

from engine import clustering as cl, som


# Exercise the same array expressions on CPU-only CI. Hardware checks below
# require real MLX and reject silent fallback.
ARRAYS = SimpleNamespace(
    gpu=None, stream=lambda device: nullcontext(), eval=lambda *arrays: None,
    array=np.asarray, arange=np.arange, where=np.where, isfinite=np.isfinite,
    min=np.min, sum=np.sum, argmin=np.argmin, int32=np.int32, float32=np.float32,
)


def sample(values, epochs=6):
    return cl.ClusterInput(None, values, np.arange(len(values)), tuple(range(values.shape[1])),
                           k=10, epochs=epochs, seed=42, side=10)


def synthetic():
    rng = np.random.default_rng(42)
    x = rng.standard_normal((24_001, 29), dtype=np.float32)
    x += rng.normal(size=(10, 29))[np.arange(len(x)) % 10]
    return sample(x)


def prototypes(data):
    train = np.random.default_rng(data.seed).choice(data.train, 10_000, replace=False)
    return cl.flowsom(replace(data, train=train, epochs=10, fit_only=True)).codes


class AcceleratorTests(unittest.TestCase):
    def test_missing_mlx_or_metal(self):
        self.addCleanup(som.metal.cache_clear)
        for module in (None, SimpleNamespace(metal=SimpleNamespace(is_available=lambda: False))):
            with patch.dict(sys.modules, {"mlx": SimpleNamespace(core=module), "mlx.core": module}):
                som.metal.cache_clear()
                self.assertIsNone(som.metal())
        data = synthetic()
        with patch.object(som, "metal", return_value=None):
            result = cl.kmeans(data)
            self.assertEqual(result.backend, "scipy-kmeans2-v1")
            np.testing.assert_array_equal(result.labels, cl._nearest_cpu(data.values, result.codes)[0])

    def test_bounded_chunks_and_ties(self):
        rng = np.random.default_rng(9)
        for k, d in ((10, 44), (100, 29), (400, 29)):
            x = rng.normal(size=(1003, d)).astype(np.float32)
            codes = rng.normal(size=(k, d))
            # The first two prototypes collapse to the same float32 vector.
            codes[:2] = 0
            codes[0, 0] = 1e-10
            x[0] = 0
            codes[3] = codes[2]
            x[-1] = codes[2]
            budget = 4 * max(k, d) * 97
            with patch.object(som, "METAL_MATRIX_BYTES", budget):
                batches = [len(ids) for _, ids, _, _ in som.metal_blocks(ARRAYS, x, codes)]
                self.assertEqual(batches, [97] * 10 + [33])
                actual = cl._nearest_metal(ARRAYS, x, codes)
            self.assertEqual(actual[0][[0, -1]].tolist(), [1, 2])
            np.testing.assert_array_equal(actual, cl._nearest_cpu(x, codes))

    def test_ambiguous_centroid_updates_and_empty_clusters(self):
        x = np.array([[0, 0], [1, 0], [2, 0], [3, 0]], np.float32)
        codes = x[[0, 2]]
        np.testing.assert_array_equal(cl._lloyd_metal(ARRAYS, x, codes), [[.5, 0], [2.5, 0]])
        with self.assertRaises(ClusterError):
            cl._lloyd_metal(ARRAYS, x, codes[[0, 0]])

    def test_partial_assignment_discarded_on_failure(self):
        x = synthetic().values
        codes = x[:100].astype(float)
        expected = cl._nearest_cpu(x, codes)
        with patch.object(som, "metal", return_value=ARRAYS), \
                patch.object(som, "METAL_MATRIX_BYTES", 4 * 100 * 4096), \
                patch.object(ARRAYS, "eval", side_effect=[None, RuntimeError("Metal")]) as sync, \
                patch.object(cl, "_nearest_cpu", wraps=cl._nearest_cpu) as fallback:
            actual = cl.nearest(x, codes)
        self.assertEqual(sync.call_count, 2)
        fallback.assert_called_once_with(x, codes, return_distances=True, standard=False)
        np.testing.assert_array_equal(actual, expected)

    def test_failed_sync_replays_cpu_without_duplicate_progress(self):
        data = synthetic()
        with patch.object(som, "metal", return_value=None):
            reference = cl.kmeans(data)
        progress = []
        with patch.object(som, "metal", return_value=ARRAYS), \
                patch.object(ARRAYS, "eval", side_effect=[None, RuntimeError("Metal"), MemoryError()]):
            result = cl.kmeans(replace(data, progress=lambda *p: progress.append(p)))
        self.assertEqual(result.backend, reference.backend)
        np.testing.assert_array_equal(result.codes, reference.codes)
        np.testing.assert_array_equal(result.labels, reference.labels)
        self.assertEqual(progress, [("kmeans", i, data.epochs) for i in range(data.epochs + 1)]
                         + [("assign",)])

    def test_fit_only_and_progress(self):
        data = synthetic()
        with patch.object(som, "metal", return_value=None):
            reference = cl.kmeans(data)
        with patch.object(som, "metal", return_value=ARRAYS), \
                patch.object(som, "METAL_MATRIX_BYTES", 4 * 29 * 4096):
            fit = cl.kmeans(replace(data, fit_only=True))
            progress = []
            result = cl.kmeans(replace(data, progress=lambda *p: progress.append(p)))
        self.assertIsNone(fit.labels)
        self.assertEqual(fit.backend, "mlx-kmeans-v1")
        np.testing.assert_array_equal(fit.codes, result.codes)
        self.assertGreaterEqual(np.mean(reference.labels == result.labels), .999)
        self.assertEqual(progress, [("kmeans", i, data.epochs) for i in range(data.epochs + 1)]
                         + [("assign",)])


def benchmark(data, mx, repeats=3):
    """Compare full Lloyd fits and assignment-only SOM against identical inputs."""
    codes = prototypes(data)
    for name, run in (("FlowSOM", lambda: cl.nearest(data.values, codes)),
                      ("K-means", lambda: cl.kmeans(data))):
        reference = None
        for backend in (None, mx):
            times, peaks = [], []
            first = None
            hardware = backend is not None and backend is not ARRAYS
            # Fail loudly on any GPU -> CPU fallback in a hardware measurement.
            guard = (patch.object(cl, "_nearest_cpu", side_effect=AssertionError("CPU fallback"))
                     if backend is not None else nullcontext())
            with patch.object(som, "metal", return_value=backend), guard:
                for _ in range(repeats):
                    if hardware:
                        mx.synchronize(mx.gpu)
                        mx.reset_peak_memory()
                    start = perf_counter()
                    result = run()
                    if hardware:
                        mx.synchronize(mx.gpu)
                    times.append(perf_counter() - start)
                    if hardware:
                        peaks.append(mx.get_peak_memory() / 2**20)
                    if name == "K-means":
                        if backend is not None and result.backend != "mlx-kmeans-v1":
                            raise AssertionError("Lloyd update fell back to CPU")
                        ids = result.labels
                    else:
                        ids = result[0]
                    if first is None:
                        first = ids.copy()
                    else:
                        np.testing.assert_array_equal(ids, first)
                    if reference is None:
                        reference = ids.copy()
                        if name == "FlowSOM":
                            distances = result[1].copy()
                    agreement = np.mean(ids == reference)
                    if name == "FlowSOM":
                        np.testing.assert_array_equal(ids, reference)
                        np.testing.assert_array_equal(result[1], distances)
                    elif agreement < .999:
                        raise AssertionError(f"K-means agreement {agreement:.8%}")
            device = "CPU" if backend is None else "NumPy simulation" if backend is ARRAYS else "MLX"
            peak = f"{max(peaks):.2f} MiB" if peaks else "n/a"
            print(f"{data.values.shape} {name} {device} median={median(times):.6f}s "
                  f"peak={peak} agreement={agreement:.8%}", flush=True)


class MetalTests(unittest.TestCase):
    def test_synthetic_metal(self):
        mx = som.metal()
        if mx is None:
            self.skipTest("MLX Metal device unavailable")
        # Exercise multiple blocks on actual hardware even for the small fixture.
        with patch.object(som, "METAL_MATRIX_BYTES", 4 * 29 * 4096):
            benchmark(synthetic(), mx, repeats=2)

    @unittest.skipUnless(os.getenv("CYTORHYTM_PBMC_FCS"), "Set CYTORHYTM_PBMC_FCS for PBMC timings")
    def test_public_pbmc_metal(self):
        from examples.benchmark_public_dataset import _prepare_matrix
        mx = som.metal()
        self.assertIsNotNone(mx, "PBMC GPU benchmark requires an accessible Metal device")
        values, _, _ = _prepare_matrix([Path(os.environ["CYTORHYTM_PBMC_FCS"])], None, "logicle", 150.)
        self.assertEqual(values.shape, (559_685, 29))
        for n in (250_000, len(values)):
            benchmark(sample(np.ascontiguousarray(values[:n]), epochs=30), mx)


if __name__ == "__main__":
    unittest.main()

"""Regression against an independent, unmodified umap-learn fit."""
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import reduction
from engine.desktop import Session
from engine.fcs import AnalysisError
from examples.make_workbench import create


class UMAPTests(unittest.TestCase):
    def test_seeded_official_fit(self):
        import numba
        import umap

        self.assertEqual(umap.__version__, "0.6.1")
        jobs = min(10, numba.config.NUMBA_NUM_THREADS)
        # Exercise both the small exact path and the native NNDescent path.
        for n, seed, k, epochs, minimum, spread, rate, negatives in (
                (128, 0, 9, 20, .25, 1.5, .1, 3),
                (4200, 42, 15, 200, .1, 1., 1., 5),
                (4200, 37, 19, 30, .2, 1.25, .8, 4)):
            with self.subTest(n=n, seed=seed):
                x = np.random.default_rng(7).standard_normal((n, 7), dtype=np.float32)
                x.setflags(write=False)
                reference = umap.UMAP(
                    n_components=2, metric="euclidean", low_memory=True, n_jobs=jobs,
                    compatibility_layout=False, optimizer="adam", random_state=seed,
                    n_neighbors=k, n_epochs=epochs, min_dist=minimum, spread=spread,
                    learning_rate=rate, negative_sample_rate=negatives)
                expected = reference.fit_transform(x)
                self.assertEqual(reference._small_data, n < 4096)
                self.assertEqual((reference._init, reference._optimizer), ("recursive", "adam"))
                for _ in range(2):
                    progress = []
                    actual, elapsed = reduction.embed(
                        x, neighbors=k, epochs=epochs, min_dist=minimum, seed=seed,
                        spread=spread, learning_rate=rate, negative_sample_rate=negatives,
                        progress=lambda *args: progress.append(args))
                    self.assertEqual(progress, [("umapFit",)])
                    self.assertGreater(elapsed, 0)
                    self.assertEqual(actual.dtype, np.dtype("<f4"))
                    np.testing.assert_array_equal(actual, expected)

    def test_sample_identity_cache_defaults_and_native_failure(self):
        import umap

        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            project = json.loads(create(root / "tubes", (151, 200)).read_text())
            session = Session(root)
            opts = dict(indices=[0, 1], parent="All", limit=128, features=["Red-A", "Blue-A", "Green-A"])
            request = dict(command="umap", project=project, protocol=2, serial=1, options=opts)
            stages = []
            result = session.dispatch(request, progress=lambda *args: stages.append(args))
            self.assertEqual(stages[-3:], [("umapInit",), ("umapFit",), ("write",)])
            expected = dict(backend="umap-learn-0.6.1-adam-v1", nJobs=reduction.umap_jobs(),
                            count=128, available=351, seed=42, neighbors=15, minDist=.1,
                            epochs=200, spread=1., learningRate=1., negativeSampleRate=5,
                            optimizer="adam", init="recursive", compatibilityLayout=False,
                            metric="euclidean", preprocessing="logicle-signals-linear-other-zscore-v1")
            self.assertEqual({k: result[k] for k in expected}, expected)
            keys = np.fromfile(root / "keys.u32", "<u4").reshape(-1, 2)
            rng = np.random.default_rng(42)
            np.testing.assert_array_equal(keys[:, 0], np.repeat([0, 1], 64))
            for i, count in enumerate((151, 200)):
                np.testing.assert_array_equal(keys[keys[:, 0] == i, 1],
                                              np.sort(rng.choice(count, 64, replace=False)))
            ref = Session(root)
            ref.evaluate(project)
            values = reduction.gather(ref, keys, opts["features"])
            std = values.std(axis=0, dtype=np.float64)
            values -= values.mean(axis=0, dtype=np.float64)
            values /= std
            values.setflags(write=False)
            direct = umap.UMAP(random_state=42, n_jobs=reduction.umap_jobs(), n_epochs=200,
                               compatibility_layout=False, optimizer="adam").fit_transform(values)
            self.assertEqual((root / "umap.f32").read_bytes(), direct.tobytes())
            with patch.object(umap.UMAP, "fit_transform", side_effect=RuntimeError("native error")), \
                    patch.object(reduction, "embed_metal_research", side_effect=AssertionError):
                with self.assertRaisesRegex(AnalysisError, "native error"):
                    session.dispatch(request)
            self.assertEqual((root / "umap.f32").read_bytes(), direct.tobytes())
            self.assertEqual((root / "keys.u32").read_bytes(), keys.tobytes())
            session.dispatch(request)
            self.assertEqual((root / "umap.f32").read_bytes(), direct.tobytes())

    def test_missing_or_wrong_backend_is_an_error(self):
        kwargs = dict(neighbors=15, epochs=20, min_dist=.1, seed=42)
        with patch.dict(sys.modules, {"umap": None}), self.assertRaisesRegex(AnalysisError, "0.6.1"):
            reduction.embed(None, **kwargs)
        with patch("umap.__version__", "0.5.9"), self.assertRaisesRegex(AnalysisError, "0.5.9"):
            reduction.embed(None, **kwargs)

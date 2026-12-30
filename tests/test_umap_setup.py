"""Version boundaries and per-user compilation, without JIT or personal files."""
import os
import shutil
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from engine import umap_setup
from macos.engine_version import engine_version


class UMAPSetupTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def write_cache(self, completed):
        for package in ("umap", "pynndescent"):
            folder = self.root / package
            folder.mkdir(exist_ok=True)
            (folder / "fit.nbi").write_bytes(b"index")
            (folder / "fit.1.nbc").write_bytes(b"native code")
        completed(4)

    @unittest.skipUnless(os.name == "posix", "Frozen Mac worker uses fcntl.flock for preparation")
    def test_cancel_retry_and_reuse(self):
        self.assertFalse(umap_setup.ready(self.root))
        with patch.object(umap_setup, "compile_examples", side_effect=InterruptedError):
            with self.assertRaises(InterruptedError):
                umap_setup.prepare(self.root, self.fail)
        self.assertFalse(umap_setup.ready(self.root))
        steps = []
        with patch.object(umap_setup, "compile_examples", side_effect=self.write_cache) as compile_:
            umap_setup.prepare(self.root, steps.append)
            umap_setup.prepare(self.root, self.fail)
            self.assertEqual(compile_.call_count, 1)
            self.assertEqual(steps, [4])
            self.assertTrue(umap_setup.ready(self.root))
            for target in ("umap/fit.nbi", "pynndescent/fit.1.nbc", "ready.json"):
                (self.root / target).write_bytes(b"damaged")
                self.assertFalse(umap_setup.ready(self.root))
                umap_setup.prepare(self.root, steps.append)
                self.assertTrue(umap_setup.ready(self.root))
            (self.root / "umap/fit.nbi").unlink()
            self.assertFalse(umap_setup.ready(self.root))

    @unittest.skipUnless(os.name == "posix", "Frozen Mac worker uses fcntl.flock for preparation")
    def test_no_false_success_on_missing_compiled_files(self):
        with patch.object(umap_setup, "compile_examples"):
            with self.assertRaises(RuntimeError):
                umap_setup.prepare(self.root, self.fail)
        self.assertFalse(umap_setup.ready(self.root))

    def test_engine_and_app_version_independence(self):
        repo = Path(__file__).resolve().parents[1]
        for folder in ("macos", "engine"):
            shutil.copytree(repo / folder, self.root / folder, ignore=shutil.ignore_patterns("__pycache__"))
        for name in ("requirements-engine.txt", "requirements-umap.txt"):
            shutil.copy(repo / name, self.root / name)
        version = engine_version(repo, [])
        for path in ("macos/Info.plist", "macos/Sources/Workspace.swift", "macos/build.sh"):
            (self.root / path).write_text("new interface")
        self.assertEqual(version, engine_version(self.root, []))
        for path in ("engine/reduction.py", "engine/desktop.py", "requirements-engine.txt",
                     "macos/worker.py", "macos/build-worker.sh"):
            (self.root / path).write_text("modified")
            self.assertNotEqual(version, engine_version(self.root, []), path)
            shutil.copy(repo / path, self.root / path)

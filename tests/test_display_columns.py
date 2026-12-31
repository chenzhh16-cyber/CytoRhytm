"""Exact display reads, private snapshot ownership and conservative fallbacks."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
import gc
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase, skipUnless
from unittest.mock import patch

import numpy as np

from engine import desktop, fcs
from engine.analysis import prepare
from engine.desktop import Session
from engine.display_columns import DisplayColumns
from examples.make_samples import create


class ViewportTests(TestCase):
    def test_viewport_budget_preserves_small_panels_and_low_memory(self):
        self.assertEqual(desktop._viewport_budget((2 << 30) - 1, 16 << 30), 64 << 20)
        self.assertEqual(desktop._viewport_budget(10 << 30, 8 << 30), 64 << 20)
        self.assertEqual(desktop._viewport_budget(10 << 30, 16 << 30), 384 << 20)
        self.assertEqual(desktop._viewport_budget(10 << 30, 64 << 30), 384 << 20)


@skipUnless(hasattr(os, "pread"), "Display snapshot cache requires POSIX pread")
class DisplayTests(TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        create(self.root / "input")
        self.paths = [str(self.root / "input" / name) for name in ("a.fcs", "b.fcs")]
        self.enterContext(patch.object(fcs, "LAZY_BYTES", 1))
        self.enterContext(patch.object(fcs, "MAP_BYTES", 1))
        self.enterContext(patch.object(fcs, "ram", return_value=8 << 30))
        self.enterContext(patch("engine.desktop.SHARED_PANEL_BYTES", 1))
        self.sample = fcs.read_sample(Path(self.paths[1]), workspace=self.root)
        self.data = self.sample.acquired
        self.prepared = prepare(self.sample, {"state": "compensated"}, {})
        self.signals = ["FITC-A", "PE-A"]
        self.store = DisplayColumns(self.root)
        self.fp = self.sample.fingerprint

    def request(self, store=None):
        (store or self.store).request(self.prepared, self.signals, self.fp)

    def test_two_axes_one_scan_exact_and_read_only(self):
        with patch("os.pread", wraps=os.pread) as read:
            self.request()
            self.request()
            self.assertEqual(read.call_count, 1)
        self.assertEqual(len(self.store.active), 2)
        for i, entry in self.data.display_columns.items():
            self.assertFalse(entry.values.flags.writeable)
            self.assertEqual(entry.values.tobytes(), self.data._source[:, i].tobytes())
            self.assertEqual(self.data[:, i].tobytes(), self.data._source[:, i].astype(float).tobytes())
            self.assertEqual(self.data[[4, 1, 4], i].tobytes(), self.data._source[[4, 1, 4], i].astype(float).tobytes())
        self.store.trim()
        with patch("os.pread", side_effect=AssertionError("unexpected rebuild")):
            self.request()
        self.assertEqual(len(self.store.active), 2)

    def test_reject_corruption_truncation_and_wrong_column(self):
        self.request()
        left, right = [item[0] for item in self.store.files.values()]
        for payload in [b"x", right.read_bytes(), b"z" * left.stat().st_size]:
            self.store.trim()
            left.chmod(0o600)
            left.write_bytes(payload)
            with patch("os.pread", wraps=os.pread) as read:
                self.request()
                self.assertEqual(read.call_count, 1)
            self.assertEqual(len(self.store.active), 2)
            for i, entry in self.data.display_columns.items():
                self.assertEqual(entry.values.tobytes(), self.data._source[:, i].tobytes())

    def test_snapshot_replaced_or_missing(self):
        path = self.data.snapshot.path
        expected = self.data._source.copy()
        path.unlink()
        path.write_bytes(b"x" * self.data.snapshot.identity[2])
        self.request()
        self.assertFalse(self.store.files)
        path.unlink()
        self.request()
        self.assertFalse(self.store.files)
        self.assertEqual(self.data[:, 0].tobytes(), expected[:, 0].astype(float).tobytes())

    def test_metadata_only_change_requires_full_clone_digest(self):
        snap = self.data.snapshot
        if not snap.offset:
            self.skipTest("requires a full-file clone")
        self.data.snapshot = replace(snap, identity=(*snap.identity[:4], -1))
        self.request()
        self.assertEqual(len(self.store.files), 2)
        path = snap.path
        path.chmod(0o600)
        with path.open("r+b") as stream:
            stream.seek(snap.offset)
            stream.write(b"oops")
        os.utime(path, ns=(snap.identity[3], snap.identity[3]))
        other = DisplayColumns(self.root)
        self.request(other)
        self.assertFalse(other.files)

    def test_preview_only_plans_used_axis(self):
        doc = dict(schema=3, paths=self.paths, fingerprints=[], selected=0, mode="unmixed",
                   gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A")
        session = Session(self.root, gate_store=self.root)
        first = session.execute("render", doc)
        doc.update(fingerprints=[s["sha"] for s in first["samples"]], selected=1)
        draft = dict(kind="rangeX", parent="All", x="FITC-A", y="PE-A", bounds=[-100, 100])
        session.execute("preview", doc, draft)
        self.assertEqual(len(session.display_store.files), 1)
        self.assertIn(3, session.prepared[1].corrected.display_columns)

    def test_guard_conditions(self):
        self.store.request(self.prepared, ["Time", "FSC-A"], self.fp)
        self.store.request(self.prepared, self.signals, "changed")
        self.store.request(prepare(self.sample, {"state": "uncompensated", "source": "embedded"}, {}),
                           self.signals, self.fp)
        self.store.request(replace(self.prepared, time_axis={"gain": 2}), self.signals, self.fp)
        for dtype in (">f4", "f8", "f4"):
            source = self.data._source.astype(dtype)
            if dtype != "f4":
                source.setflags(write=False)
            data = fcs.ColumnMatrix(source, {})
            data.snapshot = self.data.snapshot
            self.store.request(replace(self.prepared, corrected=data, sample=replace(self.sample, acquired=data)),
                               self.signals, self.fp)
        with patch.object(self.data, "snapshot", None):
            self.request()
        self.assertFalse(self.store.files)
        with patch.dict(self.data._scales, {0: None}):
            self.request()
        self.assertEqual(list(self.data.display_columns), [3])

    def test_bounded_maps_eviction_and_live_reader(self):
        size = 32 + 4 * len(self.data)
        store = DisplayColumns(self.root, budget=size, max_maps=1)
        self.request(store)
        self.assertFalse(store.files)
        store.request(self.prepared, ["PE-A"], self.fp)
        reader = self.data.display_columns[0].values
        store.request(self.prepared, ["FITC-A"], self.fp)
        self.assertEqual(store.size, size)
        self.assertEqual(list(self.data.display_columns), [3])
        self.assertEqual(reader.tobytes(), self.data._source[:, 0].tobytes())
        self.assertEqual(len(list(Path(store.storage.name).iterdir())), 1)

    def test_concurrent_requests_isolated_workers(self):
        other = DisplayColumns(self.root)
        with ThreadPoolExecutor(6) as pool:
            list(pool.map(self.request, [self.store, other] * 10))
        self.assertNotEqual(self.store.storage.name, other.storage.name)
        for store in (self.store, other):
            self.assertEqual(len(store.files), 2)
            self.assertEqual(store.size, sum(p.stat().st_size for p, _ in store.files.values()))

    def test_optional_io_failure_and_cleanup(self):
        for failure in (patch("os.pread", return_value=b""),
                        patch("os.pread", side_effect=MemoryError),
                        patch("pathlib.Path.replace", side_effect=OSError("full")),
                        patch("shutil.disk_usage", side_effect=OSError)):
            with failure:
                self.request()
            self.assertFalse(self.store.files)
            self.assertFalse(list(self.root.rglob("*.tmp")))
        self.request()
        folder = Path(self.store.storage.name)
        del self.store
        gc.collect()
        self.assertFalse(folder.exists())

    def test_low_memory_first_tube_has_a_private_snapshot(self):
        doc = dict(schema=3, paths=self.paths, fingerprints=[], selected=0, mode="unmixed",
                   gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A")
        session = Session(self.root, gate_store=self.root)
        with patch.object(desktop, "ram", return_value=8 << 30):
            first = session.execute("render", doc)
            self.assertIsNone(session.display_store)
            doc.update(fingerprints=[s["sha"] for s in first["samples"]], x="FITC-A", y="PE-A")
            session.execute("render", doc)
            self.assertEqual(len(session.display_store.files), 2)

    @patch.object(desktop, "ram", return_value=16 << 30)
    def test_session_first_plot_point_tokens_trim_and_new_worker(self, _ram):
        doc = dict(schema=3, paths=self.paths, fingerprints=[], selected=0, mode="unmixed",
                   gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A")
        session = Session(self.root, gate_store=self.root)
        first = session.execute("render", doc)
        self.assertIsNone(session.display_store)
        doc.update(fingerprints=[s["sha"] for s in first["samples"]], x="FITC-A", y="PE-A")
        session.execute("render", doc)
        self.assertFalse(session.display_store.files)
        doc.update(selected=1)
        frame = session.execute("render", doc, point_tokens=[])
        self.assertEqual(len(session.display_store.files), 2)
        with patch.object(session.display_store, "request", side_effect=AssertionError("point hit")):
            self.assertEqual(session.execute("render", doc, point_tokens=[frame["pointToken"]]), frame)
        session.trim_caches()
        self.assertFalse(session.display_store.active)
        second = Session(self.root, gate_store=self.root)
        second.execute("render", doc)
        self.assertIsNone(second.display_store)

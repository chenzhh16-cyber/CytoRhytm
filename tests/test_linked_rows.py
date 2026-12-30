"""The private linked-row protocol must exactly reproduce the public link."""
from hashlib import sha256
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import fcs, reduction
from engine.cache import Masks
from engine.desktop import Session
from examples.make_workbench import create


@unittest.skipUnless(os.name == "posix", "Swift worker detaches an open upload before mapping it")
class LinkedRowsTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.doc = json.loads(create(self.root / "samples", (800, 1200), with_time=True).read_text())
        self.session = Session(self.root)
        self.rows = np.array([[0, 1, 2], [0, 4, 1], [1, 102, 2], [1, 103, 0]], dtype="<u4")
        (self.root / "reference").mkdir()

    def request(self, color, upload=True, *, rows=None, **changes):
        rows = self.rows if rows is None else rows
        if upload:
            rows.tofile(self.root / "link-input.u32")
        spec = dict(count=len(rows), digest=sha256(rows).hexdigest(), upload=upload)
        spec.update(changes)
        command = "link" if rows.shape[1] == 2 else "linkPopulation"
        return self.session.dispatch(dict(protocol=2, command=command, color=color,
                                          project=self.doc, toolInput=spec, background=True))

    def reference(self, color):
        root = self.root / "reference"
        self.rows[:, :2].tofile(root / "keys.u32")
        reply = reduction.link(Session(root), self.doc, dict(color=color))
        return reply, (root / "linked.f32").read_bytes()

    def check(self, color, **kwargs):
        reply = self.request(color, **kwargs)
        self.assertEqual((reply, (self.root / "linked.f32").read_bytes()), self.reference(color))
        self.assertFalse((self.root / "link-input.u32").exists())

    def test_marker_only_reads_one_column_and_preserves_old_mapping(self):
        self.doc["focus"] = "Region A"
        for command, rows in (("linkPopulation", self.rows), ("link", self.rows[:, :2].copy())):
            with self.subTest(command=command):
                self.check("Red-A", rows=rows)
                cached = self.session.links[command]
                self.assertEqual(cached.keys.strides[0], rows.shape[1] * 4)
                old = cached.points
                expected = old.tobytes()
                for arr in (old, cached.keys):
                    with self.assertRaises(ValueError):
                        arr.setflags(write=True)
                (self.root / "linked.f32").unlink()
                with patch.object(reduction, "read_column", wraps=reduction.read_column) as read, \
                        patch.object(Masks, "__getitem__", side_effect=AssertionError("gate unpacked")), \
                        patch.object(reduction, "row_blocks", side_effect=AssertionError("keys rescanned")):
                    reply = self.request("Blue-A", False, rows=rows)
                self.assertEqual([call.args[2] for call in read.call_args_list], ["Blue-A"] * 2)
                self.assertEqual((reply, (self.root / "linked.f32").read_bytes()), self.reference("Blue-A"))
                self.assertIs(old, cached.points)
                self.assertEqual(expected, old.tobytes())
                self.check("", upload=False, rows=rows)
                self.check("FSC-A", upload=False, rows=rows)
        self.assertEqual(len(self.session.links), 2)

    def test_revalidate_axes_gate_lineage_cleaning_preparation_and_source(self):
        self.doc["focus"] = "Region A"
        self.check("Green-A")
        self.doc["x"] = "Orange-A"
        self.check("Blue-A", upload=False)
        self.doc["gates"][0]["bounds"] = [0, 150000, 0, 150000]
        self.check("Violet-A", upload=False)
        self.doc["exclusions"] = {self.doc["fingerprints"][0]: dict(channel="Time", intervals=[[0, .1]])}
        self.check("Time", upload=False)
        self.doc["wspTime"] = {self.doc["fingerprints"][0]: dict(gain=3)}
        self.doc["x"] = "Time"
        self.check("Red-A", upload=False)
        self.doc["wspTime"][self.doc["fingerprints"][0]]["gain"] = 2
        self.check("Red-A", upload=False)
        self.doc["focus"] = "All"
        self.check("Red-A", upload=False)
        path = Path(self.doc["paths"][0])
        path.write_bytes(path.read_bytes()[:-4] + np.float32(123).tobytes())
        with self.assertRaisesRegex(fcs.AnalysisError, "指纹"):
            self.request("Red-A", False)

    def test_cache_miss_restart_pressure_and_invalid_input(self):
        self.check("Red-A")
        for restart in (False, True):
            if restart:
                self.session = Session(self.root)
            else:
                self.session.dispatch(dict(protocol=2, command="trimCaches", project={}))
            self.assertEqual(self.request("Blue-A", False), {"needRows": True})
            self.check("Blue-A")
        self.assertEqual(self.request("Blue-A", False, digest="0"*64), {"needRows": True})
        with self.assertRaises(fcs.AnalysisError):
            self.request("", digest="0"*64)
        with self.assertRaises(fcs.AnalysisError):
            self.request("", count=len(self.rows)+1)
        for index, pair in [(0, (0, 4)), (0, (1, 0)), (3, (1, 1200)), (3, (9, 0))]:
            broken = self.rows.copy()
            broken[index, :2] = pair
            with self.assertRaises(fcs.AnalysisError):
                self.request("", rows=broken)
        self.rows[0, 1] = 2
        self.assertEqual(self.request("", False), {"needRows": True})
        self.check("")

    def test_input_only_and_uncached_fallback(self):
        with patch("engine.linked_rows.ram", return_value=self.rows.nbytes * 32):
            self.check("Red-A")
            self.assertIsNone(self.session.links["linkPopulation"].points)
            self.check("Green-A", upload=False)
        with patch("engine.linked_rows.ram", return_value=1):
            self.check("Green-A", upload=False)
            self.assertFalse(self.session.links)
            self.assertEqual(self.request("Red-A", False), {"needRows": True})

    def test_handoff_independently_hashes_sources_even_after_link(self):
        self.check("Blue-A")
        with patch("hashlib.file_digest") as digest:
            digest.return_value.hexdigest.return_value = "0" * 64
            with self.assertRaisesRegex(fcs.AnalysisError, "源数据已改变"):
                self.session.execute("handoff", self.doc)
            digest.assert_called_once()
        self.assertFalse((self.root / "handoff").exists())

    def test_chunks_sparse_and_contiguous_match_reference_on_small_memory_budget(self):
        self.doc = json.loads(create(self.root / "bigger", (65539, 75011)).read_text())
        self.doc.update(x="Blue-A", y="Orange-A", focus="Region A")
        self.rows = np.zeros((65539+75011, 3), dtype="<u4")
        self.rows[65539:, 0] = 1
        self.rows[:65539, 1] = np.arange(65539)
        self.rows[65539:, 1] = np.arange(75011)
        self.rows = np.delete(self.rows, [65548, 65551], axis=0)
        with patch("engine.linked_rows.ram", return_value=8 << 30), patch.object(fcs, "LAZY_BYTES", 1):
            self.check("Red-A")
            self.check("Green-A", upload=False)
            self.assertEqual(len(self.session.links["linkPopulation"].blocks), 2)

    def test_larger_mac_background_reads_published_secondary_snapshot(self):
        store = self.root / "shared"
        store.mkdir()
        owner = Session(self.root, gate_store=store)
        self.session = Session(self.root, gate_store=store)
        self.rows = self.rows[2:].copy()
        with patch("engine.desktop.SHARED_PANEL_BYTES", 1), patch.object(fcs, "LAZY_BYTES", 1), \
                patch.object(fcs, "MAP_BYTES", 1), patch.object(fcs, "ram", return_value=16 << 30), \
                patch("engine.desktop.ram", return_value=16 << 30):
            owner.execute("render", self.doc)
            with patch.object(fcs, "_hash_bytes", side_effect=AssertionError("second DATA scan")):
                actual = self.request("Blue-A")
            self.assertFalse(self.session.prepared[0].corrected.flags.writeable)
            self.assertLessEqual(self.session.columns.budget, (16 << 30) // 64)
            self.assertEqual((actual, (self.root / "linked.f32").read_bytes()), self.reference("Blue-A"))


if __name__ == "__main__":
    unittest.main()

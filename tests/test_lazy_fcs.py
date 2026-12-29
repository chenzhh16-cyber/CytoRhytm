"""Bitwise checks on the lazy path, including unrequested channels."""
from hashlib import sha256
import gc
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from flowio import FlowData
import numpy as np

from engine import clustering, fcs, reduction
from engine.analysis import prepare
from engine.desktop import Session
from examples.make_samples import create


class LazyFCSTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        create(self.root / "data")
        self.path = self.root / "data" / "a.fcs"
        data = self.path.read_bytes()
        self.header = data[:int(data[26:34])]
        self.values = np.linspace(-5., 1e4, 30).reshape(6, 5)
        self.values[0, 1] = -0.
        self.values[1, 2] = np.nextafter(np.float32(0), np.float32(1))
        self.enterContext(patch.object(fcs, "LAZY_BYTES", 1))

    def write(self, header, payload):
        start = len(header)
        stop = start + len(payload) - 1
        old = int(header[34:42])
        header = header.replace(f"$ENDDATA/{old}".encode(), f"$ENDDATA/{stop}".encode())
        header = header[:34] + f"{stop:8}".encode() + header[42:]
        self.assertEqual(len(header), start)
        data = header + payload + b"padding after DATA"
        self.path.write_bytes(data)
        return data

    def test_byte_orders_and_acquisition(self):
        for order, version in [("<", b"3.1"), (">", b"3.0")]:
            with self.subTest(order=order):
                header = self.header.replace(b"FCS3.1", b"FCS" + version)
                header = header.replace(b"$P3G/1.0", b"$P3G/2.5").replace(b"$P1E/0,0", b"$P1E/4,1")
                if order == ">":
                    header = header.replace(b"1,2,3,4", b"4,3,2,1")
                data = self.write(header, self.values.astype(order + "f4").tobytes())
                ref = FlowData(self.path)
                sample = fcs.read_sample(self.path)
                self.assertEqual(sample.fingerprint, sha256(data).hexdigest())
                self.assertEqual(self.path.read_bytes(), data)
                for lazy, eager in ((sample.raw, ref.as_array(False)), (sample.acquired, ref.as_array(True))):
                    self.assertIsInstance(lazy, fcs.ColumnMatrix)
                    self.assertFalse(lazy.flags.writeable)
                    self.assertFalse(lazy._columns)
                    for rows in (slice(None, None, 2), [4, 2, 2], np.arange(6) % 2 == 0, 2):
                        for col in range(-5, 0):
                            self.assertEqual(lazy[rows, col].tobytes(), eager[rows, col].tobytes())
                    self.assertFalse(lazy._columns)
                    for col in range(5):
                        self.assertEqual(lazy[:, col].tobytes(), eager[:, col].tobytes())
                        self.assertTrue(np.shares_memory(lazy[:, col], lazy[:, col]))
                    self.assertEqual(lazy[:, [4, 0, 2, 0]].tobytes(), eager[:, [4, 0, 2, 0]].tobytes())
                    for key in (np.ix_([5, 0], [4, 2, 0]), ([1, 2, 0], [4, 3, 2]), slice(1, 4)):
                        self.assertEqual(lazy[key].tobytes(), eager[key].tobytes())
                    self.assertEqual(np.asarray(lazy).tobytes(), eager.tobytes())
                    self.assertEqual(lazy.copy().tobytes(), eager.tobytes())
                    with self.assertRaises(ValueError):
                        lazy[:, 0][0] = 10

    def test_panel_preload_scales_and_memory_fallback(self):
        header = self.header.replace(b"$P3G/1.0", b"$P3G/2.5").replace(b"1,2,3,4", b"4,3,2,1")
        self.write(header, self.values.astype(">f4").tobytes())
        expected = FlowData(self.path).as_array(True)
        for limited in (False, True):
            with self.subTest(limited=limited):
                preload = fcs.PanelPreload(("FSC-A","SSC-A"), 1<<40 if limited else 1,
                                           lambda n: np.array([0, n-1]), 0 if limited else 1<<20)
                data = fcs.read_sample(self.path, preload=preload).acquired
                if limited:
                    self.assertIsNone(data.probe)
                    self.assertFalse(data._columns)
                else:
                    self.assertEqual(data.probe.tobytes(), expected[[0,-1]].tobytes())
                    self.assertFalse(data.probe.flags.writeable)
                    self.assertEqual(data._columns[0].dtype,np.float32)
                np.testing.assert_array_equal(fcs.channel_bounds(data), fcs.channel_bounds(expected))
                for i in range(data.shape[1]):
                    self.assertEqual(data[:,i].tobytes(), expected[:,i].tobytes())

    def test_snapshot_and_preparation(self):
        for disk in (True, False):
            with self.subTest(disk=disk), patch.object(fcs, "ram", return_value=1 if disk else 2**30), \
                    patch.object(fcs, "MAP_BYTES", 1):
                self.write(self.header, self.values.astype("<f4").tobytes())
                ref = FlowData(self.path).as_array(True)
                sample = fcs.read_sample(self.path, preload=("FSC-A",))
                self.path.write_bytes(b"truncated")
                prepared = prepare(sample, {"state": "compensated"}, {})
                self.assertIs(prepared.values, sample.acquired)
                self.assertEqual(list(prepared.values._columns), [0])
                self.assertEqual(prepared.values[:, 3].tobytes(), ref[:, 3].tobytes())
                self.assertEqual(prepared.values[:, -1].tobytes(), ref[:, -1].tobytes())
                self.assertFalse(prepared.values._source.flags.writeable)
                with self.assertRaises(ValueError):
                    prepared.values._source.setflags(write=True)

    def test_desktop_only_decodes_plotted_columns(self):
        doc = dict(schema=3, paths=[str(self.path)], fingerprints=[], selected=0, mode="unmixed",
                   gates=[], focus="All", scales={}, x="SSC-A", y="FSC-A")
        session = Session(self.root)
        with patch.object(fcs.ColumnMatrix, "copy", side_effect=AssertionError("full decode")):
            lazy = session.execute("render", doc)
        points = (self.root / "points.f32").read_bytes()
        self.assertEqual(set(session.prepared[0].values._columns), {0, 1})
        with patch.object(fcs, "LAZY_BYTES", 1 << 30):
            self.assertEqual(Session(self.root).execute("render", doc), lazy)
        self.assertEqual((self.root / "points.f32").read_bytes(), points)

    @unittest.skipUnless(os.name == "posix", "Desktop cache requires POSIX permissions and unlink of live maps")
    @patch.object(fcs, "ram", return_value=8 << 30)
    @patch.object(fcs, "MAP_BYTES", 1)
    @patch("engine.desktop.SHARED_PANEL_BYTES", 1)
    @patch("engine.desktop.ram", lambda: 8 << 30)
    def test_shared_columns_require_verified_source_and_intact_snapshot(self, _ram):
        store = self.root / "shared"
        store.mkdir()
        doc = dict(schema=3, paths=[str(self.path)], fingerprints=[], selected=0, mode="already",
                   gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A")
        owner = Session(self.root, gate_store=store)
        frame = owner.execute("render", doc)
        doc["fingerprints"] = [frame["samples"][0]["sha"]]
        original = np.asarray(owner.prepared[0].corrected)
        path = next(store.glob("*.f32"))
        self.assertIn(path.stat().st_size, (original.size * 4, self.path.stat().st_size))
        self.assertEqual(path.stat().st_mode & 0o777, 0o400)

        def reopen():
            return Session(self.root, gate_store=store).analysis_view(doc, [0], "All")

        with patch.object(fcs, "_hash_bytes", side_effect=AssertionError("second DATA scan")):
            view = reopen()
        self.assertEqual(np.asarray(view.prepared[0].corrected).tobytes(), original.tobytes())
        self.assertFalse(view.prepared[0].corrected.flags.writeable)
        # A changed cache identity, even at identical length, forces revalidation.
        path.chmod(0o600)
        with patch.object(fcs, "_hash_bytes", wraps=fcs._hash_bytes) as scan:
            fresh = reopen()
            self.assertTrue(scan.called)
        self.assertEqual(np.asarray(fresh.prepared[0].corrected).tobytes(), original.tobytes())
        del owner
        gc.collect()
        self.assertFalse(path.exists())
        self.assertEqual(np.asarray(view.prepared[0].corrected).tobytes(), original.tobytes())
        data = self.path.read_bytes()
        self.path.write_bytes(data[:-4] + np.float32(999).tobytes())
        with self.assertRaisesRegex(fcs.AnalysisError, "指纹"):
            reopen()

    @patch.object(fcs, "ram", return_value=8 << 30)
    @patch.object(fcs, "MAP_BYTES", 1)
    def test_transpose_partial_tiles_and_disk_fallback(self, _ram):
        # Two whole tiles followed by both a short tile and a short read.
        values = np.arange(53 * 5, dtype=float).reshape(53, 5)
        values += 2.**-35
        for dtype in (np.dtype(">f4"), np.dtype("<f8")):
            expected = values.astype(dtype)
            with fcs.backing_store(expected.nbytes) as store:
                writer = fcs._ChannelWriter(store, expected.shape, dtype, 3)
                for i in range(0, len(expected), 3):
                    writer.append(i, expected[i:i+3])
                actual = fcs.mapped_array(store, expected.shape, order="F", dtype=dtype)
            self.assertTrue(actual.flags.f_contiguous)
            self.assertEqual(actual.tobytes(), expected.tobytes())
        with patch.object(fcs.shutil, "disk_usage", side_effect=OSError), \
                patch.object(fcs, "_clone_file", return_value=False):
            sample = fcs.read_sample(self.path, workspace=self.root)
        self.assertEqual(np.asarray(sample.acquired).tobytes(), FlowData(self.path).as_array(True).tobytes())
        self.assertFalse(list(self.root.glob("*.f32")))

    @unittest.skipUnless(os.name == "posix", "Desktop cache requires POSIX permissions and unlink of live maps")
    @patch.object(fcs, "ram", return_value=8 << 30)
    @patch.object(fcs, "MAP_BYTES", 1)
    def test_import_defers_marker_copy_for_clone_and_sequential_fallback(self, _ram):
        def copy_file(stream, target):
            target.write_bytes(self.path.read_bytes())
            return True

        for clone in (copy_file, lambda *_: False):
            with self.subTest(clone=clone), TemporaryDirectory() as tmp, \
                    patch.object(fcs, "_clone_file", side_effect=clone):
                workspace = Path(tmp)
                data = self.write(self.header, self.values.astype("<f4").tobytes())
                expected = FlowData(self.path).as_array(True)
                with patch.object(fcs, "_ChannelWriter", side_effect=AssertionError("transposed on import")):
                    owner = fcs.read_sample(self.path, workspace=workspace)
                    self.assertEqual(owner.fingerprint, sha256(data).hexdigest())
                    with patch.object(fcs, "_hash_bytes", side_effect=AssertionError("second scan")):
                        reader = fcs.read_sample(self.path, workspace=workspace, expected=owner.fingerprint)
                    self.assertTrue(reader.raw._source.flags.c_contiguous)
                    self.assertEqual(reader.acquired[:, 2].tobytes(), expected[:, 2].tobytes())
                self.path.write_bytes(b"truncated after import")
                matrix = reader.acquired
                with patch.object(fcs, "backing_store", wraps=fcs.backing_store) as create_store:
                    matrix.prepare_markers()
                    matrix.prepare_markers()
                    self.assertEqual(create_store.call_count, 1)
                self.assertTrue(matrix._marker_source.flags.f_contiguous)
                self.assertFalse(matrix._marker_source.flags.writeable)
                for i in range(5):
                    self.assertEqual(matrix[:, i].tobytes(), expected[:, i].tobytes())

    @patch.object(fcs, "MAP_BYTES", 1)
    def test_regular_reads_do_not_build_marker_storage(self):
        session = Session(self.root, gate_store=self.root)
        with patch("engine.desktop.ram", return_value=8 << 30):
            self.assertIsNone(session.column_store([(None, 0, 0, 80 << 20)] * 3))
            self.assertEqual(session.column_store([(None, 0, 0, 80 << 20)] * 4), self.root)
        with patch("engine.desktop.ram", return_value=16 << 30):
            self.assertIsNone(session.column_store([(None, 0, 0, 80 << 20)] * 30))
        with patch.object(fcs, "_ChannelWriter", side_effect=AssertionError("transposed on import")), \
                patch.object(fcs, "_clone_file", side_effect=AssertionError("unexpected clone")):
            with patch.object(fcs, "ram", return_value=16 << 30):
                fcs.read_sample(self.path, workspace=self.root)
            with patch.object(fcs, "ram", return_value=8 << 30):
                sample = fcs.read_sample(self.path)
                prepare(sample, {"state": "uncompensated", "source": "embedded"}, {})
                with patch.object(fcs, "MAP_BYTES", 32 << 20):
                    fcs.read_sample(self.path, workspace=self.root)

    @patch.object(fcs, "ram", return_value=8 << 30)
    @patch.object(fcs, "MAP_BYTES", 1)
    def test_compact_medians_match_double_with_permutations_and_scaled_tubes(self, _ram):
        # The mean of adjacent floats is not representable in float32.
        self.values[:2, 3] = [1, np.nextafter(np.float32(1), np.float32(2))]
        header = self.header.replace(b"$P3G/1.0", b"$P3G/2.5").replace(b"1,2,3,4", b"4,3,2,1")
        self.write(header, self.values.astype(">f4").tobytes())
        paths = [str(self.path), str(self.path.with_name("b.fcs"))]
        doc = dict(schema=3, paths=paths, fingerprints=[], selected=0, mode="already",
                   gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A")
        session = Session(self.root)
        session.execute("render", doc)
        keys = np.array([[0,0],[0,1],[0,3],[0,5],[1,0],[1,2],[1,3]], dtype="<u4")
        labels = np.array([0,0,1,1,1,1,1], dtype=np.uint8)
        names = ["PE-A", "Time", "FITC-A", "FSC-A"]
        args = session, keys, labels, names, 3
        with patch.object(clustering, "BLOCK", 3):
            for scale in (None, "linear", "asinh", "logicle", "wide"):
                with patch.object(clustering, "_unscaled_columns", return_value=None):
                    expected = clustering._phenotypes(*args, scale)
                with patch.object(clustering, "_scratch_column", wraps=clustering._scratch_column) as scratch:
                    result = clustering._phenotypes(*args, scale)
                    self.assertEqual({call.args[1] for call in scratch.call_args_list}, {np.float32, np.float64})
                self.assertEqual(result, expected)
                self.assertEqual(result[0][0][0], 1 + 2.**-24)
                self.assertEqual(result[0][2], [])
        # A software correction precludes using the original FCS values.
        session.execute("render", dict(doc, mode="embedded"))
        values = reduction.gather(session, keys, names, transform="linear", dtype=float)
        with patch.object(fcs.ColumnMatrix, "unscaled_column", side_effect=AssertionError("used raw")):
            medians = clustering.marker_medians(*args)
        self.assertEqual(medians, [np.median(values[labels == j], axis=0).tolist() for j in (0,1)] + [[]])

    def test_unused_nonfinite_and_overflow_rejected_on_read(self):
        for value, exponent in [(np.nan, b"0,0"), (np.inf, b"0,0"), (1e30, b"4,1")]:
            with self.subTest(value=value), np.errstate(over="ignore"):
                self.values[-1, 3] = value
                header = self.header.replace(b"$P4E/0,0", b"$P4E/" + exponent)
                self.write(header, self.values.astype("<f4").tobytes())
                with self.assertRaisesRegex(fcs.AnalysisError, "非有限"):
                    fcs.read_sample(self.path, preload=("FSC-A",))

    def test_nonstandard_layouts_go_through_flowio(self):
        for kind, bits, dtype in [(b"D", b"64", "<f8"), (b"I", b"16", "<u2"), (b"F", b"16", "<f4")]:
            with self.subTest(kind=kind):
                header = self.header.replace(b"$DATATYPE/F", b"$DATATYPE/" + kind)
                header = header.replace(b"B/32/", b"B/" + bits + b"/")
                self.write(header, np.arange(30, dtype=dtype).tobytes())
                ref = FlowData(self.path)
                with patch.object(fcs, "_flow", wraps=fcs._flow) as flow:
                    sample = fcs.read_sample(self.path)
                self.assertEqual([call.args[1] for call in flow.call_args_list], [True, False])
                self.assertIsInstance(sample.raw, np.ndarray)
                self.assertEqual(sample.raw.tobytes(), ref.as_array(False).tobytes())
                self.assertEqual(sample.acquired.tobytes(), ref.as_array(True).tobytes())

    def test_compression_flag_and_packed_integer_never_use_float_path(self):
        # FlowIO 1.4 ignores a compression keyword and rejects 12-bit integers.
        # Both decisions must be delegated to it, even for a float-sized DATA.
        compressed = self.header.replace(b"$P3S/CD4", b"$COMPR/1")
        self.assertIn(b"$COMPR/1", compressed)
        packed = self.header.replace(b"$DATATYPE/F", b"$DATATYPE/I").replace(b"B/32/", b"B/12/")
        with patch.object(fcs, "_flow", wraps=fcs._flow) as flow:
            self.write(compressed, self.values.astype("<f4").tobytes())
            self.assertIsInstance(fcs.read_sample(self.path).raw, np.ndarray)
            self.write(packed, bytes(120))
            with self.assertRaises(fcs.AnalysisError):
                fcs.read_sample(self.path)
        self.assertEqual([call.args[1] for call in flow.call_args_list], [True, False, True, False])

"""Bitwise checks on the lazy path, including unrequested channels."""
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from flowio import FlowData
import numpy as np

from engine import fcs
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

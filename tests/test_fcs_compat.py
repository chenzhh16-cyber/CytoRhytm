"""Independent packed records and cross-version desktop analysis regression."""
from hashlib import sha256
import json
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import numpy as np
from flowio import FlowData

from engine.analysis import automatic_mode
from engine.desktop import Session
from engine.fcs import AnalysisError, ColumnMatrix, align, read_sample
from engine.run import run
from examples.make_samples import create, TRUTH


def fixture(version, payload, *, total=2, datatype="F", order="1,2,3,4", extra=None,
            supplemental=b"", names=("FSC-A", "SSC-A")):
    meta = dict(PAR=len(names), TOT=total, DATATYPE=datatype, BYTEORD=order, NEXTDATA=0, CYT="Test")
    for i, name in enumerate(names, 1):
        meta.update({f"P{i}N": name, f"P{i}E": "0,0", f"P{i}B": 32, f"P{i}R": 65536})
    if version == "2.0":
        meta["MODE"] = "L"
    else:
        meta.update(BEGINDATA="00000000", ENDDATA="00000000")
    if supplemental:
        meta.update(BEGINSTEXT="00000000", ENDSTEXT="00000000")
    meta.update(extra or {})

    def text():
        return ("/" + "".join(f"${k}/{str(v).replace('/', '//')}/"
                              for k, v in meta.items() if v is not None)).encode()

    a = 58 + len(text())
    start = a + len(supplemental)
    stop = start + len(payload) - 1
    if supplemental:
        meta.update(BEGINSTEXT=f"{a:08}", ENDSTEXT=f"{start-1:08}")
    if version != "2.0":
        meta.update(BEGINDATA=f"{start:08}", ENDDATA=f"{stop:08}")
    header = f"FCS{version}    " + "".join(f"{x:8}" for x in (58, a-1, start, stop, 0, 0))
    return header.encode() + text() + supplemental + payload + b"00000000"


class CompatibilityTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.path = self.root / "tube.fcs"

    def read(self, data):
        self.path.write_bytes(data)
        sample = read_sample(self.path)
        self.assertEqual(sample.fingerprint, sha256(data).hexdigest())
        self.assertEqual(self.path.read_bytes(), data)
        self.assertFalse(sample.raw.flags.writeable)
        self.assertFalse(sample.acquired.flags.writeable)
        return sample

    def test_header_only_legacy_log_gain_and_mask(self):
        for order, fmt in [("2,1", ">"), ("1,2", "<")]:
            data = fixture("2.0", struct.pack(fmt + "4H", 0x8100, 400, 512, 30),
                           datatype="I", order=order,
                           extra=dict(P1B=16, P2B=16, P1R=1024, P1E="4,0", P2G=2))
            s = self.read(data)
            ref = FlowData(self.path)
            np.testing.assert_array_equal(s.raw, [[256, 400], [512, 30]])
            np.testing.assert_array_equal(s.acquired, [[10, 200], [100, 15]])
            self.assertEqual(s.raw.tobytes(), ref.as_array(False).tobytes())
            self.assertEqual(s.acquired.tobytes(), ref.as_array(True).tobytes())

    def test_legacy_review_skips_plausible_spill(self):
        for key, status in [({"DFC1TO2": "0.13"}, "legacy"), ({"COMP": "1"}, "legacy"),
                            ({"P2E": None, "P2G": 2}, "unscaled")]:
            data = fixture("2.0", struct.pack("<4I", 1, 2, 3, 4), total=None,
                           datatype="I", names=("A", "B"),
                           extra=dict(SPILL="2,A,B,1,.1,.2,1", **key))
            s = self.read(data)
            self.assertEqual(automatic_mode(s), status)
            self.assertEqual(run([self.path])["samples"][0]["import_review"], status)
            np.testing.assert_array_equal(s.acquired, [[1, 2], [3, 4]])

    def test_mixed_f32_u32_same_width_and_supplemental_keywords(self):
        for order, fmt in [("1,2,3,4", "<"), ("4,3,2,1", ">")]:
            payload = struct.pack(fmt + "fIfI", -3.5, 0x7fc00000, 1.25, 31)
            with patch("engine.fcs.LAZY_BYTES", 1):
                s = self.read(fixture("3.2", payload, order=order, names=("/FITC/A/", "Time"),
                                      extra=dict(P1G=2, P2R=2**32, P2G=4, TIMESTEP=.25),
                                      supplemental=b"|$P2DATATYPE|I|$P1ANALYTE|CD4|"))
            self.assertEqual(s.channels[0].marker, "CD4")
            self.assertEqual(s.detectors, ("/FITC/A/", "Time"))
            np.testing.assert_array_equal(s.raw, [[-3.5, 0x7fc00000], [1.25, 31]])
            np.testing.assert_array_equal(s.acquired, [[-3.5, 0x7fc00000 / 4], [1.25, 7.75]])

    def test_mixed_packed_widths_double_precision_and_repeated_features(self):
        fields = dict(P1B=8, P1DATATYPE="I", P1R=128, P2B=64, P2DATATYPE="D",
                      P3B=16, P3R=1024, P3DATATYPE="I", P3E="4,1",
                      P4DATATYPE="I", P5DATATYPE="I", P4R=2**128, P5R=2**128,
                      P4S="Regions", P5S="Regions")
        values = (255, 1 + 2**-50, 512, 2**32-1, 15)
        names = ("A", "B", "C", "Regions0", "Regions1")
        samples = []
        for order, fmt in [("1,2,3,4", "<"), ("4,3,2,1", ">")]:
            data = fixture("3.2", struct.pack(fmt + "BdHII", *values), order=order,
                           total=1, names=names, extra=fields)
            with patch("engine.fcs.MAP_BYTES", 1):
                s = self.read(data)
            samples.append(s)
            np.testing.assert_array_equal(s.raw, [[127, values[1], 512, 2**32-1, 15]])
            np.testing.assert_array_equal(s.acquired, [[127, values[1], 100, 2**32-1, 15]])
        self.assertEqual(align(samples).detectors, names)
        changed = self.read(data.replace(b"4S/Regions", b"4S/Changed"))
        with self.assertRaisesRegex(AnalysisError, "标记物或单位"):
            align([s, changed])

    def test_float_snapshot_and_spectral_compensation(self):
        for version in ("2.0", "3.2"):
            data = fixture(version, struct.pack(">4f", -1, 2, 3, 4), order="4,3,2,1",
                           names=("A", "B"), extra=dict(CYT="FACSDiscover S8", SPILL="2,A,B,1,.1,.2,1"))
            self.path.write_bytes(data)
            with (patch("engine.fcs.LAZY_BYTES", 1), patch("engine.fcs.MAP_BYTES", 1),
                  patch("engine.fcs.ram", return_value=4 << 30)):
                s = read_sample(self.path, workspace=self.root)
                self.assertIsInstance(s.raw, ColumnMatrix)
                self.assertEqual(automatic_mode(s), "spectral")
                with patch("engine.fcs._hash_bytes", side_effect=AssertionError("snapshot missed")):
                    again = read_sample(self.path, workspace=self.root, expected=s.fingerprint)
                np.testing.assert_array_equal(again.raw, [[-1, 2], [3, 4]])

    def test_four_versions_auto_compensation_gates_reopen_export(self):
        create(self.root / "inputs")
        data = (self.root / "inputs/a.fcs").read_bytes()
        versions = ["2.0", "3.0", "3.1", "3.2"]
        paths = []
        for version in versions:
            p = self.root / (version + ".fcs")
            p.write_bytes(b"FCS" + version.encode() + data[6:])
            paths.append(str(p))
        doc = dict(schema=3, paths=paths, selected=0, mode="auto", fingerprints=[],
                   gates=[], focus="All", x="", y="", scales={}, density=True)
        session = Session(self.root)
        frame = session.execute("render", doc)
        doc["fingerprints"] = [s["sha"] for s in frame["samples"]]
        doc.update(gates=[dict(id="Fit", parent="All", kind="rangeX", x="FITC-A",
                               y="PE-A", xScale="linear", bounds=[15, 17])], focus="Fit")
        for idx in (0, 3):
            doc["selected"] = idx
            session = Session(self.root)
            frame = session.execute("render", doc)
            self.assertEqual([s["version"] for s in frame["samples"]], versions)
            for prep, masks in zip(session.prepared, session.masks):
                np.testing.assert_array_equal(prep.corrected[:, :4], TRUTH[:, :4])
                np.testing.assert_array_equal(masks["Fit"], TRUTH[:, 2] == 16)
        session.execute("export", doc)
        manifest = json.loads((self.root / "export/manifest.json").read_text())
        self.assertEqual([s["fcs_version"] for s in manifest["samples"]], versions)
        self.assertTrue(all(s["compensation"]["applied"] for s in manifest["samples"]))

    def test_reject_ambiguous_and_inexact_data(self):
        payload = struct.pack("<4f", 1, 2, 3, 4)
        for version in ("2.0", "3.2"):
            for invalid in [dict(MODE="C"), dict(BYTEORD="1,3,2,4"), dict(NEXTDATA=1),
                            dict(P1B=64), dict(PAR=3), dict(COMPRESSION="gzip"), dict(P2N="FSC-A")]:
                with self.subTest(version=version, invalid=invalid), self.assertRaises(AnalysisError):
                    self.read(fixture(version, payload, extra=invalid))
            data = fixture(version, payload)
            for invalid in (data[:-9], data[:34] + b"      90" + data[42:],
                            data.replace(payload, payload[:-4] + struct.pack("<f", float("nan")))):
                with self.assertRaises(AnalysisError):
                    self.read(invalid)
        for bad in [dict(P1DATATYPE="A"), dict(P1DATATYPE="D"), dict(P3DATATYPE="I"), dict(P1E="4,1")]:
            with self.assertRaises(AnalysisError):
                self.read(fixture("3.2", payload, extra=bad))
        with self.assertRaisesRegex(AnalysisError, "精确"):
            self.read(fixture("3.2", struct.pack("<Qf", 2**53+1, 1), total=1,
                              extra=dict(P1B=64, P1R=2**64, P1DATATYPE="I")))

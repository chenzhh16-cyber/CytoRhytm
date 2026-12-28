"""Offline v0.1 tests. All inputs are generated under TemporaryDirectory."""
from contextlib import redirect_stderr, redirect_stdout
import csv
from hashlib import sha256
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from unittest.mock import patch
from flowio import FlowData
from flowutils import transforms
import numpy as np

from engine.__main__ import main
from engine.analysis import prepare
from engine.fcs import AnalysisError, align, read_sample
from engine.gates import populations, statistics
from engine.run import read_plan, run
from examples.make_samples import create, TRUTH, DETECTORS

PLAN = Path(__file__).resolve().parents[1] / "examples" / "plan.json"
EMBEDDED = {"state": "uncompensated", "source": "embedded"}


class EngineTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.src = self.folder / "samples"
        create(self.src)
        self.a, self.b = sorted(self.src.glob("*.fcs"))
        self.out = self.folder / "result"
        self.plan = read_plan(PLAN)
        self.samples = [read_sample(f) for f in [self.a, self.b]]

    def patch_file(self, before, after):
        original = self.a.read_bytes()
        self.assertEqual(original.count(before), 1)
        self.assertEqual(len(before), len(after))
        path = self.src / "other.fcs"
        path.write_bytes(original.replace(before, after))
        return path

    def test_metadata_raw_and_acquired(self):
        sample = self.samples[0]
        self.assertEqual(sample.detectors, DETECTORS)
        self.assertEqual(sample.channels[2].marker, "CD4")
        self.assertEqual([c.role for c in sample.channels], ["fsc", "ssc", "signal", "signal", "time"])
        self.assertEqual(sample.raw.shape, (6, 5))
        self.assertEqual(sample.raw[0, 2], -4)
        np.testing.assert_array_equal(sample.raw[:, -1], TRUTH[:, -1])
        np.testing.assert_allclose(sample.acquired[:, -1], TRUTH[:, -1] * .01)
        self.assertFalse(sample.raw.flags.writeable)
        scaled = read_sample(self.patch_file(b"$P3G/1.0", b"$P3G/2.0"))
        np.testing.assert_array_equal(scaled.raw, sample.raw)
        np.testing.assert_array_equal(scaled.acquired[:, 2], sample.raw[:, 2] / 2)

    def test_float_and_double_snapshots_match_flowio(self):
        data = self.a.read_bytes()
        start, stop = int(data[26:34]), int(data[34:42])
        header = data[:start].replace(b"$P3G/1.0", b"$P3G/2.5").replace(b"$P1E/0,0", b"$P1E/4,1")
        path = self.src / "precision.fcs"
        for kind, width in (("F",4), ("D",8), ("I",4)):
            for order in ("<", ">"):
                for mapped in (False, True):
                    with self.subTest(kind=kind, order=order, mapped=mapped):
                        dtype = order + ("u" if kind == "I" else "f") + str(width)
                        values = (np.arange(30) * 1048577 if kind == "I" else np.linspace(-5, 1e4, 30))
                        payload = values.astype(dtype).tobytes()
                        end = start + len(payload) - 1
                        text = header.replace(b"$DATATYPE/F", b"$DATATYPE/" + kind.encode())
                        if order == ">":
                            text = text.replace(b"1,2,3,4", b"4,3,2,1")
                        if width == 8:
                            text = text.replace(b"B/32/", b"B/64/")
                            text = text.replace(f"$ENDDATA/{stop}".encode(), f"$ENDDATA/{end}".encode())
                            text = text[:34] + f"{end:8}".encode() + text[42:]
                        original = text + payload + b"trailing padding"
                        path.write_bytes(original)
                        expected = FlowData(path)
                        with patch("engine.fcs.MAP_BYTES", 1 if mapped else 1 << 30):
                            result = read_sample(path)
                        self.assertEqual(result.raw.tobytes(), expected.as_array(False).tobytes())
                        self.assertEqual(result.acquired.tobytes(), expected.as_array(True).tobytes())
                        self.assertEqual(result.fingerprint, sha256(original).hexdigest())
                        self.assertEqual(path.read_bytes(), original)
                        self.assertFalse(result.acquired.flags.writeable)

    def test_versions_truncated_nonfinite_and_multidataset(self):
        file30 = self.patch_file(b"FCS3.1", b"FCS3.0")
        self.assertEqual(read_sample(file30).version, "3.0")
        for before, after in [(b"FCS3.1", b"FCS2.0"), (b"$TOT/6", b"$TOT/5"),
                              (b"$PAR/5", b"$PAR/4"), (b"$NEXTDATA/0", b"$NEXTDATA/1"),
                              (b"1,2,3,4", b"1,2,4,3")]:
            with self.subTest(after=after), self.assertRaises(AnalysisError):
                read_sample(self.patch_file(before, after))
        file30.write_bytes(self.a.read_bytes()[:-20])
        with self.assertRaises(AnalysisError):
            read_sample(file30)
        file30.write_bytes(self.a.read_bytes()[:-4] + np.array([np.nan], dtype="<f4").tobytes())
        with self.assertRaisesRegex(AnalysisError, "非有限"):
            read_sample(file30)

    def test_bad_offset_fails_closed(self):
        data = self.a.read_bytes()
        stop = int(data[34:42])
        data = data[:34] + f"{stop+1:8}".encode() + data[42:]
        self.a.write_bytes(data.replace(f"$ENDDATA/{stop}".encode(), f"$ENDDATA/{stop+1}".encode()))
        with self.assertRaisesRegex(AnalysisError, "1 字节"):
            read_sample(self.a)

    def test_identity_reorder_filter_and_join(self):
        panel = align(self.samples)
        self.assertEqual(panel.columns[1], (4, 2, 3, 0, 1))
        matrix, keys = panel.select()
        np.testing.assert_array_equal(matrix[:6], matrix[6:])
        self.assertEqual(np.unique(keys, axis=0).shape, (12, 2))
        masks = {s.id: s.raw[:, s.detectors.index("FSC-A")] > 20 for s in panel.samples}
        selected, ids = panel.select(masks)
        perm = np.random.default_rng(14).permutation(len(ids))
        self.assertEqual(len(ids), 8)
        for event, (slot, index) in zip(selected[perm], ids[perm]):
            s = self.samples[slot]
            self.assertTrue(masks[s.id][index])
            np.testing.assert_array_equal(event, s.raw[index, list(panel.columns[slot])])
        renamed = self.a.rename(self.src / "renamed.fcs")
        self.assertEqual(read_sample(renamed).id, self.samples[0].id)
        with self.assertRaisesRegex(AnalysisError, "重复样本"):
            align([read_sample(renamed), self.samples[0]])
        with self.assertRaisesRegex(AnalysisError, "掩码"):
            panel.select({s.id: np.ones(3, bool) for s in panel.samples})

    def test_channel_conflicts(self):
        for before, after, error in [(b"FSC-A", b"SSC-A", "重名"),
                                      (b"$P3N/FITC-A", b"$P3N/FAKE-A", "缺少 FITC-A"),
                                      (b"CD4", b"CD8", "标记物 CD8 重名"),
                                      (b"CD4", b"CD9", "标记物或单位不一致")]:
            with self.subTest(after=after), self.assertRaisesRegex(AnalysisError, error):
                run([self.a, self.patch_file(before, after)], output=self.out)
            self.assertFalse(self.out.exists())

    def test_compensation_preserves_source_and_column_order(self):
        for s in self.samples:
            saved = s.raw.copy()
            result = prepare(s, EMBEDDED, {})
            indices = [s.detectors.index(k) for k in DETECTORS]
            np.testing.assert_allclose(result.corrected[:, indices[:-1]], TRUTH[:, :-1])
            np.testing.assert_array_equal(result.corrected[:, indices[-1]], s.acquired[:, indices[-1]])
            np.testing.assert_array_equal(s.raw, saved)
            explicit = dict(EMBEDDED, source="explicit", detectors=["FITC-A", "PE-A"],
                            matrix=[[1, .125], [.25, 1]])
            np.testing.assert_allclose(prepare(s, explicit, {}).corrected, result.corrected)

    def test_ambiguous_or_duplicate_compensation(self):
        s = self.samples[0]
        for config in [{"state": "unknown"}, {"state": "uncompensated"},
                       {"state": "compensated", "source": "embedded"}, dict(EMBEDDED, matrix=[])]:
            with self.assertRaises(AnalysisError):
                prepare(s, config, {})
        for cfg in [{"state": "compensated"}, {"state": "uncompensated", "source": "none"}]:
            result = prepare(s, cfg, {})
            self.assertFalse(result.compensation["applied"])
            np.testing.assert_array_equal(result.values, s.acquired)
            with self.assertRaisesRegex(AnalysisError, "重复补偿"):
                prepare(result, EMBEDDED, {})

    def test_bad_matrices(self):
        for detectors, matrix in [(["BAD"], [[1]]), (["PE-A", "PE-A"], [[1, 0], [0, 1]]),
                                  (["Time"], [[1]]), (["PE-A"], [[0]]), (["PE-A"], [[np.nan]]),
                                  (["PE-A", "FITC-A"], [[1, 2], [2, 4]]), (["PE-A"], [[1, 2]])]:
            with self.assertRaises(AnalysisError):
                prepare(self.samples[0], dict(EMBEDDED, source="explicit", detectors=detectors,
                                               matrix=matrix), {})

    def test_transforms(self):
        rule = {"t": 262144, "m": 4.5, "a": 0, "w": .5}
        result = prepare(self.samples[0], EMBEDDED, {
            "FITC-A": dict(rule, kind="logicle"),
            "PE-A": {"kind": "asinh", "cofactor": 5},
            "FSC-A": {"kind": "linear", "t": 100, "a": 0}})
        np.testing.assert_allclose(transforms.logicle_inverse(result.values[:, 2], None, **rule),
                                   TRUTH[:, 2], atol=1e-9)
        np.testing.assert_allclose(result.values[:, 3], np.arcsinh(TRUTH[:, 3]/5))
        np.testing.assert_allclose(result.values[:, 0], TRUTH[:, 0]/100)
        np.testing.assert_array_equal(result.corrected[:, 2], TRUTH[:, 2])
        for bad in [{"kind": "asinh", "cofactor": 0}, dict(rule, kind="logicle", w=3),
                    {"kind": "unknown"}, {"kind": "linear", "t": 0, "a": 0}]:
            with self.assertRaises(AnalysisError):
                prepare(self.samples[0], EMBEDDED, {"PE-A": bad})

    def test_tree_boundaries_and_quadrants(self):
        gates = self.plan["gates"]
        all_quads = [dict(gates[-1], id=q, region=q) for q in ["Q1", "Q2", "Q3", "Q4"]]
        for sample in self.samples:
            p = prepare(sample, EMBEDDED, self.plan["transforms"])
            masks = populations(p, gates[:-1] + all_quads)
            np.testing.assert_array_equal(np.flatnonzero(masks["Cells"]), [1, 2, 3, 4, 5])
            np.testing.assert_array_equal(np.flatnonzero(masks["Subset"]), [1, 2, 3, 4])
            self.assertEqual([np.flatnonzero(masks[g["id"]]).tolist() for g in all_quads],
                             [[], [1, 3], [2], [4]])
            np.testing.assert_array_equal(sum(masks[g["id"]] for g in all_quads), masks["Subset"])
            half_open = dict(gates[0], upper_inclusive=False)
            np.testing.assert_array_equal(np.flatnonzero(populations(p, [half_open])["Cells"]), [1, 2, 3])
            triangle = dict(gates[1], parent="All", vertices=[[20, 20], [40, 20], [30, 25]])
            np.testing.assert_array_equal(np.flatnonzero(populations(p, [triangle])["Subset"]), [1, 2, 3])
            stats = list(statistics(populations(p, gates), gates))
            self.assertEqual(stats[-1]["pct_parent"], 50)
            self.assertAlmostEqual(stats[-1]["pct_all"], 100*2/6)

    def test_empty_parent_and_invalid_rules(self):
        gates = self.plan["gates"]
        gates[0]["bounds"] = [100, 120, 0, 90]
        p = prepare(self.samples[0], EMBEDDED, {})
        stats = list(statistics(populations(p, gates), gates))
        self.assertEqual(stats[1]["pct_parent"], 0)
        self.assertIsNone(stats[2]["pct_parent"])
        a = gates[0]
        for gate in [dict(a, id="All"), dict(a, parent="Cells"), dict(a, x="CD4"),
                     dict(a, bounds=[1,1,1,2]), dict(a, y=a["x"]), dict(a, id="=Bad"),
                     dict(a, kind="TYPO"), dict(a, bounds=[1, 2, 3, np.inf]),
                     dict(gates[1], parent="All", vertices=[[1,0],[2,0],[3,0]])]:
            with self.subTest(gate=gate), self.assertRaises(AnalysisError):
                populations(p, [gate])

    def test_cli_inspect_and_export(self):
        originals = [path.read_bytes() for path in [self.a, self.b]]
        paths = [str(self.a), str(self.b)]
        text = StringIO()
        with redirect_stdout(text):
            self.assertEqual(main(["inspect", *paths]), 0)
        obj = json.loads(text.getvalue())
        self.assertEqual(obj["samples"][1]["panel_to_source"], [5, 3, 4, 1, 2])
        self.assertEqual(obj["samples"][1]["compensation"], {"state": "unknown"})
        self.assertEqual(obj["samples"][0]["sha256"], sha256(originals[0]).hexdigest())
        with redirect_stdout(StringIO()):
            self.assertEqual(main(["analyze", *paths, "--plan", str(PLAN), "--out", str(self.out)]), 0)
        self.assertEqual([path.read_bytes() for path in [self.a, self.b]], originals)
        obj = json.loads((self.out / "manifest.json").read_text())
        self.assertEqual(obj["plan"], self.plan)
        self.assertTrue(obj["samples"][1]["compensation"]["applied"])

        def rows(name):
            with (self.out / name).open(encoding="utf-8-sig", newline="") as stream:
                return list(csv.DictReader(stream))

        self.assertEqual([int(r["source_column"]) for r in rows("channels.csv")][5:], [5,3,4,1,2])
        self.assertEqual([int(r["count"]) for r in rows("statistics.csv")], [6,5,4,2]*2)
        events = rows("events.csv")
        self.assertEqual(len(events), 12)
        for s in self.samples:
            self.assertEqual([r["row_index"] for r in events if r["Q2"] == "1" and r["sample_id"] == s.id],
                             ["1", "3"])
        with self.assertRaisesRegex(AnalysisError, "未覆盖"):
            run(paths, output=self.out)

    def test_failures_are_atomic(self):
        files = [self.a, self.b]
        self.plan["per_sample"] = {self.samples[1].id: {"state": "unknown"}}
        with self.assertRaisesRegex(AnalysisError, "b.fcs"):
            run(files, output=self.out, plan=self.plan)
        self.assertEqual(list(self.folder.iterdir()), [self.src])
        config = self.folder / "test.json"
        for text in ('{"gates":[],"gates":[]}', 'null', '{"compensation":{},"gates":[],"typo":1}'):
            config.write_text(text)
            err = StringIO()
            with redirect_stderr(err):
                self.assertEqual(main(["analyze", str(self.a), "--out", str(self.out),
                                       "--plan", str(config)]), 2)
            self.assertIn("分析未完成", err.getvalue())
            self.assertFalse(self.out.exists())

    def test_csv_injection_protection(self):
        f = self.patch_file(b"$P3S/CD4", b"$P3S/=A1")
        run([f], output=self.out)
        self.assertIn("'=A1", (self.out / "channels.csv").read_text())
        self.assertIn('"marker": "=A1"', (self.out / "manifest.json").read_text())


if __name__ == "__main__":
    unittest.main()

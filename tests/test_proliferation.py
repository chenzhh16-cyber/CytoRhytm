"""Synthetic, disposable FCS inputs through the native desktop command."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import flowio
import numpy as np

from engine.desktop import PROTOCOL, Session
from engine.fcs import AnalysisError


class ProliferationTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.session = Session(self.root)
        self.doc = dict(schema=2, paths=[], fingerprints=[], selected=0, mode="already",
                        gates=[], focus="All", scales={"Dye-A": "asinh"}, x="FSC-A", y="SSC-A")
        self.rng = np.random.default_rng(5)
        self.settings = dict(center=16384, ratio=2, last=3)

    def peaks(self, counts, sigma=.07, ratio=2):
        return np.concatenate([16384 / ratio**i * np.exp2(self.rng.normal(0, sigma, n))
                               for i, n in enumerate(counts)])

    def tube(self, values, reverse=False):
        path = self.root / f"{len(self.doc['paths'])}.fcs"
        channels = ["FSC-A", "SSC-A", "Dye-A"]
        a = np.arange(len(values))
        array = np.column_stack([a+1, a+2, values])
        if reverse:
            channels.reverse()
            array = array[:, ::-1]
        with path.open("xb") as stream:
            flowio.create_fcs(stream, array.ravel(), channels)
        self.doc["paths"].append(str(path))

    def run_tool(self, **kwargs):
        options = dict(parent="All", channel="Dye-A", indices=list(range(len(self.doc["paths"]))),
                       confirmed=True, template=self.settings)
        options.update(kwargs)
        result = self.session.dispatch(dict(protocol=PROTOCOL, project=self.doc, command="proliferation",
                                            toolInput=options))["result"]
        return json.loads(json.dumps(result, allow_nan=False))["rows"]

    def test_suggest_confirm_and_batch(self):
        self.tube(self.peaks([600, 1200, 2400, 4800]))
        self.tube(self.peaks([800]), reverse=True)
        self.tube(self.peaks([0, 0, 0, 500]))
        preview, = self.run_tool(indices=[0], template=None, confirmed=False)
        self.assertNotIn("metrics", preview)
        template = preview["suggestion"]
        self.assertAlmostEqual(template["center"] / 16384, 1, delta=.02)
        self.assertEqual(template["last"], 3)
        batch = self.run_tool(template=template)
        a, b, c = [row["metrics"] for row in batch]
        self.assertEqual(a["counts"], [600, 1200, 2400, 4800])
        self.assertEqual(a["precursors"], [600]*4)
        self.assertAlmostEqual(sum(a["percentages"]), 100)
        self.assertEqual(a["percentDivided"], 75)
        self.assertEqual(a["divisionIndex"], 1.5)
        self.assertEqual(a["proliferationIndex"], 2)
        self.assertEqual(a["expansionIndex"], 3.75)
        self.assertEqual(b["percentDivided"], 0)
        self.assertIsNone(b["proliferationIndex"])
        self.assertEqual(b["expansionIndex"], 1)
        self.assertEqual(c["divisionIndex"], 3)
        self.assertEqual(c["percentDivided"], 100)
        self.assertEqual(c["expansionIndex"], 8)

    def test_spacing_and_nonbinary_dye_ratio(self):
        self.tube(self.peaks([600, 1200, 2400, 4800], ratio=1.84))
        preview, = self.run_tool(template=None, confirmed=False)
        self.assertAlmostEqual(preview["suggestion"]["ratio"], 1.84, delta=.02)
        row, = self.run_tool(template=dict(self.settings, ratio=1.84))
        self.assertEqual(row["metrics"]["percentDivided"], 75)
        row, = self.run_tool(template=dict(self.settings, center=14000, ratio=1.84))
        self.assertEqual(row["reason"], "offset")
        self.assertNotIn("metrics", row)

    def test_corrected_intensities_and_exclusions(self):
        dye = np.r_[self.peaks([500, 1000]), [-200] * 12, [0] * 8, [24000] * 5]
        path = self.root / "compensated.fcs"
        a = np.arange(len(dye))
        other = np.full(len(dye), 32000)
        raw = np.column_stack([a+1, a+2, dye + .25 * other, other])
        with path.open("xb") as stream:
            flowio.create_fcs(stream, raw.ravel(), ["FSC-A", "SSC-A", "Dye-A", "Other-A"],
                              metadata_dict={"spillover": "2,Other-A,Dye-A,1,0.25,0,1"})
        self.doc.update(paths=[str(path)], mode="embedded")
        row, = self.run_tool()
        self.assertEqual((row["total"], row["positive"], row["included"]), (1525, 1505, 1500))
        self.assertEqual(row["metrics"]["counts"], [500, 1000, 0, 0])
        self.assertEqual(row["metrics"]["percentDivided"], 50)
        self.assertAlmostEqual(row["metrics"]["percentages"][1], 100 * 2 / 3)
        self.doc["mode"] = "raw"
        self.assertNotIn("metrics", self.run_tool()[0])

    def test_single_peak_needs_confirmation(self):
        self.tube(self.peaks([0, 900]))
        row, = self.run_tool(template=None, confirmed=False)
        self.assertNotIn("metrics", row)
        self.assertEqual(row["suggestion"]["last"], 0)
        self.assertAlmostEqual(row["suggestion"]["center"] / 8192, 1, delta=.02)
        # An external G0 control is necessary to assign this single mode to G1.
        self.assertEqual(self.run_tool()[0]["metrics"]["percentDivided"], 100)

    def test_rejections_are_per_tube_and_have_no_indices(self):
        self.tube(self.peaks([299]))
        self.tube(np.r_[self.peaks([900]), np.zeros(100)])
        self.tube(np.exp2(self.rng.uniform(10.5, 14.5, 6000)))
        self.tube(self.peaks([0, 0, 0, 0, 800]))
        self.tube(np.r_[self.peaks([900]), np.full(100, 262143)])
        self.tube(self.peaks([980, 0, 0, 0, 20]))
        self.tube(self.peaks([1200, 5]))
        rows = self.run_tool()
        self.assertEqual([r["reason"] for r in rows],
                         ["few", "positive", "overlap", "coverage", "saturation", "outside", "weak"])
        self.assertTrue(all("metrics" not in r for r in rows))

    def test_gates_and_cleaning_and_permuted_channel(self):
        self.tube(self.peaks([600, 1200]))
        self.tube(self.peaks([650, 1200]), reverse=True)
        self.session.evaluate(self.doc)
        self.doc["fingerprints"] = [s.fingerprint for s in self.session.panel.samples]
        first, second = self.doc["fingerprints"]
        gate = dict(id="live", kind="rangeX", parent="All", x="FSC-A", y="SSC-A", bounds=[1, 600])
        self.doc.update(gates=[gate], exclusions={first: dict(intervals=[[1, 100]])},
                        tubeGates={second:dict(gates=[])})
        a, b = self.run_tool(parent="live")
        self.assertEqual(a["metrics"]["counts"], [500, 0, 0, 0])
        self.assertEqual(b["reason"], "missing")
        gate["bounds"] = [9999, 10000]
        self.assertEqual(self.run_tool(indices=[0], parent="live")[0]["reason"], "empty")

    def test_validation(self):
        self.tube(self.peaks([600]))
        for patch in (dict(indices=[-1]), dict(indices=[0,0]), dict(indices=[True]), dict(confirmed=False),
                      dict(template=None), dict(channel="FSC-A"), dict(channel="absent"),
                      dict(template=dict(self.settings, center=float("nan"))),
                      dict(template=dict(self.settings, last=11)), dict(template=dict(self.settings, ratio=1))):
            with self.subTest(patch=patch), self.assertRaises(AnalysisError):
                self.run_tool(**patch)

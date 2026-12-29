"""Desktop compensation decisions must follow the tube through the whole analysis."""
import gc
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import flowio
import numpy as np

from engine.desktop import Session
from engine.fcs import AnalysisError
from examples.make_samples import create, DETECTORS, MARKERS, SPILL, TRUTH


class AutomaticCompensationTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        create(self.root / "data")
        self.paths = sorted(str(p) for p in (self.root / "data").glob("*.fcs"))
        self.session = Session(self.root, gate_store=self.root)
        self.doc = dict(schema=3, paths=self.paths[:1], fingerprints=[], selected=0, mode="auto",
                        gates=[], focus="All", scales={}, x="", y="", density=True)

    def tearDown(self):
        # Release mapped FCS snapshots before Windows removes the fixture.
        self.session = None
        gc.collect()

    def fixture(self, filename, metadata, detectors=DETECTORS):
        path = self.root / filename
        with path.open("xb") as stream:
            flowio.create_fcs(stream, TRUTH.ravel(), list(detectors), list(MARKERS),
                              metadata_dict={"timestep": "0.01", **metadata})
        return str(path)

    @staticmethod
    def labels(frame):
        return [c["name"] for c in frame["channels"] if c["compensated"]]

    def test_streamed_panel_permutation_gate_and_export(self):
        first = self.session.execute("render", self.doc)
        self.assertEqual(self.labels(first), ["FITC-A", "PE-A"])
        self.assertEqual(first["samples"][0]["matrixSource"], "embedded")
        seed = self.session.prepared[0]
        self.doc["fingerprints"] = [seed.sample.fingerprint]
        self.doc["paths"] = self.paths + [self.fixture("third.fcs", {"spillover": SPILL, "cyt": "Aurora"})]
        result = self.session.execute("appendBatch", self.doc)
        self.assertEqual([s["matrixSource"] for s in result["samples"]], ["embedded", "none"])
        self.assertIs(seed, self.session.prepared[0])
        self.doc["fingerprints"] += [s["sha"] for s in result["samples"]]
        self.doc.update(x="FITC-A", y="PE-A", scales={}, selected=2)
        gate = dict(kind="rangeX", parent="All", x="FITC-A", y="PE-A", bounds=[15,17])
        self.assertEqual(self.session.execute("preview", self.doc, gate)["counts"], [2])
        self.doc["gates"] = [dict(gate, id="Fit")]
        view = self.session.execute("render", self.doc)
        self.assertEqual(self.labels(view), [])
        for i,p in enumerate(self.session.prepared):
            np.testing.assert_allclose(p.corrected[:, self.session.panel.columns[i]][:,:4], TRUTH[:,:4])
            self.assertEqual(view["samples"][i]["stats"][-1]["count"], 2)
        self.session.execute("export", self.doc)
        manifest = json.loads((self.root/"export"/"manifest.json").read_text())
        self.assertEqual([s["compensation"]["applied"] for s in manifest["samples"]], [True,True,False])

    def test_skip_processed_and_spectral_even_with_matching_nonidentity_matrix(self):
        for i, (file, metadata) in enumerate([
            ("tube (Unmixed)", {}), ("已解混", {}), ("Compensated", {}),
            ("a", {"fil":"Original_Unmixed.fcs"}), ("b", {"UNMIXED":"TRUE"}),
            ("c", {"Compensation Applied":"yes"}), ("d", {"APPLY COMPENSATION":"FALSE"}),
            ("e", {"cyt":"Aurora"}), ("f", {"software":"SpectroFlo"}),
            ("g", {"Unmixing Matrix":"1,2,3"}), ("h", {"cyt":"BD FACSDiscover S8"}),
        ]):
            with self.subTest(i=i):
                path = self.fixture(file+".fcs", {"spillover":SPILL, **metadata})
                result = self.session.execute("render",dict(self.doc,paths=[path],scales={}))
                self.assertIn(result["samples"][0]["automatic"], ("processed","disabled","spectral"))
                self.assertEqual(self.labels(result), [])
                p = self.session.prepared[0]
                self.assertIs(p.corrected, p.sample.acquired)
        for prefix in ("Comp-", "Unmixed-"):
            path = self.fixture(prefix+"tube.fcs", {"spillover":SPILL.replace("PE-A",prefix+"PE-A")},
                                [*DETECTORS[:3],prefix+"PE-A","Time"])
            result = self.session.execute("render",dict(self.doc,paths=[path],scales={}))
            self.assertEqual(result["samples"][0]["automatic"], "processed")
            self.assertEqual(self.labels(result), [])

    def test_missing_identity_invalid_and_conflicting_keywords(self):
        for i, (status, meta) in enumerate([
            ("missing", {}), ("identity", {"spillover":"2,PE-A,FITC-A,1,0,0,1"}),
            ("invalid", {"spillover":"2,PE-A,FITC-A,1,1,1,1"}),
            ("invalid", {"spillover":"2,PE-A,FITC-A,1,nan,1,1"}),
            ("invalid", {"spillover":"bad"}), ("invalid", {"spillover":SPILL.replace("PE-A","SSC-A")}),
            ("invalid", {"spillover":SPILL.replace("PE-A","Missing")}),
            ("invalid", {"spillover":SPILL,"spill":SPILL.replace("0.25","0.35")}),
            ("embedded", {"spill":SPILL}), ("embedded", {"spillover":SPILL,"spill":SPILL}),
        ]):
            with self.subTest(meta=meta):
                path = self.fixture(f"uncompensated_{i}.fcs",meta)
                frame = self.session.execute("render",dict(self.doc,paths=[path],scales={}))
                self.assertEqual(frame["samples"][0]["automatic"],status)
                self.assertEqual(bool(self.labels(frame)),status=="embedded")

    @patch("engine.fcs.LAZY_BYTES", 1)
    @patch("engine.desktop.SHARED_PANEL_BYTES", 1)
    def test_switch_recomputes_from_source_and_invalidates_cached_gates(self):
        self.doc.update(paths=self.paths, x="FITC-A", y="PE-A", gates=[
            dict(id="Fit", kind="rangeX", parent="All", x="FITC-A", y="PE-A", bounds=[15,17])])
        first = self.session.execute("render",self.doc,point_tokens=[])
        self.doc["fingerprints"] = [s["sha"] for s in first["samples"]]
        sha = self.doc["fingerprints"][0]
        raw = dict(self.doc,tubeModes={sha:"raw"})
        second = self.session.execute("render",raw,point_tokens=[first["pointToken"]])
        self.assertNotEqual(second["pointToken"],first["pointToken"])
        self.assertEqual(self.labels(second),[])
        self.assertEqual([s["stats"][-1]["count"] for s in second["samples"]],[0,2])
        for indices in ([1], [0]):
            view = self.session.analysis_view(raw,indices,"All")
            self.assertEqual(view.prepared[view.slots[indices[0]]].compensation["applied"], indices==[1])
        restored = self.session.execute("render",self.doc)
        self.assertEqual(restored["samples"],first["samples"])
        np.testing.assert_allclose(self.session.prepared[0].corrected[:,:4],TRUTH[:,:4])
        with self.assertRaises(AnalysisError):
            self.session.execute("render",dict(self.doc,tubeModes={sha:"unknown"}))

    def test_legacy_wsp_and_residual(self):
        frame = self.session.execute("render",dict(self.doc,mode="unmixed"))
        sha = frame["samples"][0]["sha"]
        self.assertEqual(self.labels(frame),[])
        self.doc.update(fingerprints=[sha],x=frame["x"],y=frame["y"])
        legacy = dict(self.doc,mode="unmixed",tubeModes={sha:"auto"})
        self.assertEqual(self.labels(self.session.execute("render",legacy)),["FITC-A","PE-A"])
        adjustment = dict(detectors=["PE-A","FITC-A"],matrix=[[1,.25],[0,1]])
        explicit = self.session.execute("render",dict(self.doc,wspMatrices={sha:adjustment}))
        self.assertEqual(explicit["samples"][0]["matrixSource"],"explicit")
        adjusted = self.session.execute("render",dict(self.doc,mode="raw",residual=adjustment))
        self.assertEqual(self.labels(adjusted),["FITC-A"])
        adjusted = self.session.execute("render",dict(self.doc,residual=adjustment))
        self.assertEqual(self.labels(adjusted),["FITC-A","PE-A"])
        np.testing.assert_allclose(self.session.prepared[0].corrected[:,2], TRUTH[:,2]-.25*TRUTH[:,3])

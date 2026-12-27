"""The native worker and CLI must agree in source row space."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import numpy as np

from engine.desktop import Session
from engine import reduction
from engine.fcs import AnalysisError
from engine.run import run
from examples.make_samples import create
from examples.make_workbench import create as demo


class DesktopTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        create(self.root / "inputs")
        self.session = Session(self.root)
        paths = sorted(str(p) for p in (self.root / "inputs").glob("*.fcs"))
        self.doc = dict(schema=2, paths=paths, fingerprints=[], selected=0, mode="embedded",
                        gates=[], focus="All", scales={}, x="", y="", density=True)
        self.initial = self.session.execute("render", self.doc)
        self.doc["fingerprints"] = [s["sha"] for s in self.initial["samples"]]

    def points(self):
        return np.fromfile(self.root / "points.f32", dtype="<f4").reshape(-1, 2)

    def test_render_and_alignment(self):
        self.assertEqual((self.doc["x"], self.doc["y"]), ("FSC-A", "SSC-A"))
        self.assertEqual(self.doc["scales"]["FITC-A"], "logicle")
        self.assertEqual(self.initial["count"], 6)
        self.doc.update(x="FITC-A", y="PE-A")
        self.session.execute("render", self.doc)
        first = self.points()
        self.assertTrue(((0 < first) & (first < 1)).all())
        self.doc.update(selected=1, density=False)
        self.session.execute("render", self.doc)
        np.testing.assert_array_equal(first, self.points())

    def test_nested_gates_keep_the_original_point_positions(self):
        original = self.points()
        fits = self.session.initial_axis.cache_info().misses
        for name, bounds, rows in (("outer", [20, 50], [1, 2, 3, 4]),
                                   ("inner", [30, 40], [2, 3]), ("empty", [1, 2], [])):
            self.doc["gates"].append(dict(id=name, parent=self.doc["focus"], kind="rangeX",
                                          x="FSC-A", y="SSC-A", bounds=bounds))
            self.doc["focus"] = name
            frame = self.session.execute("render", self.doc)
            self.assertEqual(frame["count"], len(rows))
            self.assertEqual(sum(frame["histogram"]), len(rows))
            self.assertEqual(frame["axes"], self.initial["axes"])
            np.testing.assert_array_equal(self.points(), original[rows])
        self.assertEqual(self.session.initial_axis.cache_info().misses, fits)

    def test_initial_range_tracks_tube_channel_scale_and_cleaning(self):
        doc = json.loads(demo(self.root / "demo", (4000, 4000)).read_text())
        other = dict(doc, selected=1)
        signal = dict(other, x="Blue-A")
        log = dict(signal, scales={**doc["scales"], "Blue-A": "log10"})
        cleaned = dict(log, exclusions={doc["fingerprints"][1]: dict(intervals=[[1, 1800]])})
        for project in (doc, other, signal, log, cleaned, dict(cleaned, ranges={"SSC-A": [10000, 60000]}),
                        dict(cleaned, fullRange=True), log):
            with self.subTest(selected=project["selected"], x=project["x"], scale=project["scales"][project["x"]],
                              cleaned="exclusions" in project, manual="ranges" in project, full=project.get("fullRange")):
                root = Session(self.root).execute("render", project)
                child = self.session.execute("render", dict(project, focus="Region A"))
                self.assertLess(child["count"], root["count"])
                self.assertEqual(child["axes"], root["axes"])

    def test_preview_commit_export(self):
        gates = json.loads((Path(__file__).resolve().parents[1] / "examples/plan.json").read_text())["gates"]
        gates[0]["parent"] = "All"
        self.doc["scales"].update({"FITC-A": "asinh", "PE-A": "asinh"})
        for gate, n in zip(gates, (5, 4, 2)):
            self.doc.update(x=gate["x"], y=gate["y"])
            counts = self.session.execute("preview", self.doc, gate)["counts"]
            self.assertEqual(counts[1 if gate["kind"] == "quadrant" else 0], n)
            if len(counts) == 4:
                self.assertEqual(sum(counts), 4)
            self.doc["gates"].append(gate)
            self.doc["focus"] = gate["id"]
            frame = self.session.execute("render", self.doc)
            self.assertEqual(frame["count"], n)
            self.assertEqual([s["stats"][-1]["count"] for s in frame["samples"]], [n, n])
        before = self.points()
        restored = Session(self.root)
        restored.execute("render", json.loads(json.dumps(self.doc)))
        np.testing.assert_array_equal(before, self.points())
        restored.execute("export", self.doc)
        target = self.root / "export"
        plan = json.loads((target / "plan.json").read_text())
        run(self.doc["paths"], output=self.root / "cli", plan=plan)
        for filename in ("statistics.csv", "channels.csv", "events.csv"):
            self.assertEqual((self.root / "cli" / filename).read_bytes(), (target / filename).read_bytes())

    def test_log_histogram_and_frozen_gate(self):
        self.doc.update(x="FITC-A", y="PE-A")
        self.doc["scales"].update({"FITC-A": "log10", "PE-A": "log10"})
        frame = self.session.execute("render", self.doc)
        self.assertEqual((frame["count"], frame["pointCount"], sum(frame["histogram"])), (6, 1, 2))
        self.assertEqual(len(frame["histogram"]), 256)
        self.doc["gates"] = [dict(id="positive", parent="All", x="FITC-A", y="PE-A",
                                   kind="rangeX", xScale="log10", bounds=[0, 2])]
        self.doc["focus"] = "positive"
        self.doc["scales"]["FITC-A"] = "logicle"
        self.doc["ranges"] = {"FITC-A": [20, 100]}
        frame = self.session.execute("render", self.doc)
        self.assertEqual((frame["count"], frame["pointCount"], sum(frame["histogram"])), (2, 0, 0))
        for masks in self.session.masks:
            np.testing.assert_array_equal(np.flatnonzero(masks["positive"]), [2, 3])
        cache = self.session.columns.cache_info()
        self.session.execute("render", self.doc)
        self.assertEqual(cache.misses, self.session.columns.cache_info().misses)
        self.session.execute("export", self.doc)
        self.doc["scales"]["FITC-A"] = "log10"
        self.doc["ranges"] = {"FITC-A": [0, 100]}
        with self.assertRaises(AnalysisError):
            self.session.execute("render", self.doc)

    def test_joint_rows_and_reverse_gate(self):
        options = dict(indices=[0, 1], parent="All", limit=7, features=["FITC-A", "PE-A"])
        keys, available = reduction.select_rows(self.session, options)
        self.assertEqual(available, 12)
        np.testing.assert_array_equal(np.bincount(keys[:, 0]), [3, 4])
        np.testing.assert_array_equal(keys, reduction.select_rows(self.session,options)[0])
        all_keys, _ = reduction.select_rows(self.session,dict(options,limit=0))
        values = reduction.gather(self.session,all_keys,options["features"])
        np.testing.assert_array_equal(values[:6],values[6:])
        self.doc.update(gates=[dict(id="Box",parent="All",kind="rangeX",x="FSC-A",y="SSC-A",
                                     bounds=[20, 40])],focus="Box")
        self.session.evaluate(self.doc)
        filtered, total = reduction.select_rows(self.session,dict(options,limit=0,parent="Box"))
        self.assertEqual(total, 6)
        np.testing.assert_array_equal(filtered[:,1],[1,2,3,1,2,3])
        keys.tofile(self.root/"keys.u32")
        reduction.link(self.session,self.doc,{"color":"PE-A"})
        linked = np.fromfile(self.root/"linked.f32",dtype="<f4").reshape(-1,4)
        np.testing.assert_array_equal(linked[:,3],np.isin(keys[:,1],[1,2,3]))
        for wrong in (keys[::-1], np.vstack((keys[:1],keys)), np.array([[0,6]]), np.array([[2,0]])):
            with self.assertRaises(AnalysisError):
                reduction.gather(self.session,wrong,options["features"])
        with self.assertRaises(AnalysisError):
            reduction.fit(self.session,options)

    def test_missing_or_changed_source(self):
        original = self.doc["fingerprints"]
        for cmd in ("render", "export"):
            with self.assertRaisesRegex(AnalysisError, "指纹"):
                self.session.execute(cmd, dict(self.doc, fingerprints=original[::-1]))
        self.assertFalse((self.root / "export").exists())
        with self.assertRaisesRegex(AnalysisError, "找不到"):
            self.session.execute("render", dict(self.doc, paths=["missing.fcs"]))
        self.assertEqual(self.session.execute("render", self.doc)["count"], 6)

    def test_extended_tools_include_edges(self):
        for kind, geometry, expected in [
            ("ellipse", dict(bounds=[10, 50, 10, 30]), [0, 1, 2, 3]),
            ("rangeX", dict(bounds=[20, 40]), [1, 2, 3]),
            ("rangeY", dict(bounds=[25, 30]), [4]),
            ("lasso", dict(vertices=[[10, 20], [40, 20], [40, 30], [10, 30]]), [0, 1, 2, 3]),
        ]:
            with self.subTest(kind=kind):
                gate = dict(id="test", kind=kind, parent="All", x="FSC-A", y="SSC-A", **geometry)
                counts = self.session.execute("preview", self.doc, gate)["counts"]
                self.assertEqual(counts, [len(expected)])
                for i in range(2):
                    doc = dict(self.doc, selected=i, gates=[gate], focus="test")
                    self.assertEqual(self.session.execute("render", doc)["count"], len(expected))
                    self.assertEqual(np.flatnonzero(self.session.masks[i]["test"]).tolist(), expected)
        for kind in ("rangeX", "rangeY", "ellipse"):
            with self.assertRaises(AnalysisError):
                self.session.execute("preview", self.doc, dict(gate, kind=kind, bounds=[0, 0]))

    def test_invalid_preview_and_protocol(self):
        with self.assertRaisesRegex(AnalysisError, "父门"):
            self.session.execute("preview", self.doc, dict(parent="previous"))
        messages = [dict(protocol=v, serial=i, command="render", project=self.doc)
                    for i, v in enumerate([1, 2])]
        result = subprocess.run([sys.executable, "-m", "engine.desktop", str(self.root)],
                                input="".join(json.dumps(item) + "\n" for item in messages),
                                capture_output=True, check=True, text=True, timeout=30)
        first, second = map(json.loads, result.stdout.splitlines())
        self.assertIn("error", first)
        self.assertEqual((second["serial"], second["count"]), (1, 6))

    def test_unmixed_bypasses_embedded_matrix(self):
        self.doc.update(x="FITC-A", y="PE-A", mode="unmixed")
        self.session.execute("render", self.doc)
        untouched = self.points()
        for mode in ("already", "raw"):
            self.session.execute("render", dict(self.doc, mode=mode))
            np.testing.assert_array_equal(untouched, self.points())
        self.session.execute("render", dict(self.doc, mode="embedded"))
        self.assertFalse(np.array_equal(untouched, self.points()))

"""The native worker and CLI must agree in source row space."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import flowio
import numpy as np

from engine.desktop import Session, transform_axis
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

    def test_fit_gate_is_local_and_omits_offscreen_events(self):
        # A low scatter population with one extreme on each axis and a much
        # brighter population in the same tube. Select independently of FSC/SSC.
        path = self.root / "scatter.fcs"
        a = np.arange(200)
        low = np.column_stack((a + 100, a + 200, np.ones(len(a))))
        low[0, 0], low[-1, 1] = 1e7, 1e8
        values = np.vstack((low, np.tile([50000, 70000, 0], (2000, 1))))
        with path.open("xb") as stream:
            flowio.create_fcs(stream, values.ravel(), ["FSC-A", "SSC-A", "Blue-A"])
        gate = dict(id="low", parent="All", kind="rangeX", x="Blue-A", y="SSC-A",
                    xScale="linear", bounds=[0.5, 1.5])
        doc = dict(self.doc, paths=[str(path)], fingerprints=[], mode="already",
                   scales={}, gates=[gate], focus="low")
        initial = self.session.execute("render", doc)
        members = self.session.masks[0]["low"].copy()
        full = self.session.execute("render", dict(doc, fullRange=True))
        manual = dict(doc, fullRange=True, ranges={"FSC-A": [1, 20]})
        self.assertEqual(self.session.execute("render", manual)["piled"], 200)
        np.testing.assert_array_equal(self.points()[:, 0], -1.)
        fit = self.session.execute("render", dict(manual, fitGate=True))
        self.assertEqual((fit["count"], fit["pointCount"], sum(fit["histogram"])), (200, 200, 199))
        self.assertEqual((fit["piled"], fit["histogramPiled"]), (2, 1))
        xy = self.points()
        self.assertEqual((xy < 0).sum(), 2)
        self.assertTrue((np.ptp(xy[(xy >= 0).all(axis=1)], axis=0) > .85).all())
        self.assertEqual(full["pointCount"], 200)
        for j in range(2):
            self.assertLess(fit["axes"][j]["maximum"], 500)
            self.assertGreater(initial["axes"][j]["maximum"], 40000)
            self.assertGreaterEqual(fit["axes"][j]["rail"][-1], 1e7)
        self.assertEqual(fit["samples"], initial["samples"])
        np.testing.assert_array_equal(members, self.session.masks[0]["low"])
        self.assertEqual(self.session.execute("render", manual)["piled"], 200)
        np.testing.assert_array_equal(self.points()[:, 0], -1.)
        self.assertEqual(self.session.execute("render", doc), initial)
        # Changing the rule under the same ID must not reuse an old viewport.
        gate["bounds"] = [-.5, .5]
        moved = self.session.execute("render", dict(doc, fitGate=True))
        self.assertEqual(moved["pointCount"], 2000)
        self.assertGreater(moved["axes"][0]["minimum"], 40000)

    def test_fit_gate_small_empty_and_log_axes(self):
        gate = dict(id="small", parent="All", kind="rangeX", x="FSC-A", y="SSC-A", bounds=[10, 20])
        doc = dict(self.doc, fitGate=True, gates=[gate], focus="small", y="FITC-A",
                   scales={**self.doc["scales"], "FITC-A":"log10"})
        small = self.session.execute("render", doc)
        self.assertEqual((small["count"], small["pointCount"], sum(small["histogram"])), (2, 2, 2))
        np.testing.assert_array_equal(self.points()[:, 1], -1.)
        self.assertLess(small["axes"][0]["maximum"], 21)
        self.assertGreater(small["axes"][1]["minimum"], 0)
        gate["bounds"] = [30, 31]
        single = self.session.execute("render", doc)
        self.assertEqual(single["pointCount"], 1)
        np.testing.assert_allclose(self.points(), [[.5,.5]])
        gate["bounds"] = [0, 1]
        empty = self.session.execute("render", doc)
        self.assertEqual(empty["count"], 0)
        self.assertEqual(empty["axes"], self.session.execute("render", dict(doc, fitGate=False))["axes"])

    def test_panel_domains_and_log_edges_are_display_only(self):
        files = []
        for i, tail in enumerate((-1e3, -1e8)):
            path = self.root / f"tail{i}.fcs"
            data = np.column_stack(([tail, 0, 1e-6, .1, 1., 10., 100., 1e8], np.arange(8)+i))
            with path.open("wb") as f:
                flowio.create_fcs(f, data.ravel(), ["FL", "SSC-A"], metadata_dict={"p2r": "65536"})
            files.append(str(path))
        doc = dict(self.doc, paths=files, mode="already", fingerprints=[], x="FL", y="SSC-A",
                   scales={"FL":"log10"}, gates=[dict(id="true", parent="All", kind="rangeX",
                   x="FL", y="SSC-A", xScale="log10", bounds=[0., 2.])])
        for scale in ("log10", "wide", "logicle", "asinh", "linear"):
            doc["scales"]["FL"] = scale
            view = self.session.execute("render", doc)
            other = self.session.execute("render", dict(doc, selected=1))
            for axis, ref in zip(view["axes"], other["axes"]):
                self.assertEqual((axis["low"], axis["high"]), (ref["low"], ref["high"]))
            self.assertLess(ref["low"], 0)
            self.assertTrue(8 < ref["high"] < 20)
            for masks in self.session.masks:
                np.testing.assert_array_equal(np.flatnonzero(masks["true"]), [4,5,6])
            axis = view["axes"][0]
            if scale in ("wide", "logicle"):
                zero = next(t["position"] for t in axis["ticks"] if t["label"] == "0")
                self.assertTrue(0 < zero < 1)
                self.assertTrue(axis["minorTicks"])
            if scale != "log10":
                continue
            self.assertTrue(0 < axis["minimum"] < 1e-6)
            self.assertIn("10²", [t["label"] for t in axis["ticks"]])
            self.assertTrue(any(abs(axis["low"]+u*(axis["high"]-axis["low"])-np.log10(2)) < 1e-10 for u in axis["minorTicks"]))
            self.assertEqual((view["piled"], view["pointCount"], sum(view["histogram"])), (2, 8, 6))
            np.testing.assert_array_equal(self.points()[:2, 0], -1)
            self.assertTrue(np.all((self.points()[2:, 0] > 0) & (self.points()[2:, 0] < 1)))
            manual = self.session.execute("render", dict(doc, ranges={"FL":[.01,1e3]}))
            np.testing.assert_array_equal(self.points()[:3, 0], -1)
            self.assertEqual(self.points()[-1, 0], -1)
            self.assertEqual(sum(manual["histogram"]), 4)
            self.assertGreater(self.points()[3, 0], 0)
            full = self.session.execute("render", dict(doc, fullRange=True))
            self.assertLess(full["axes"][0]["low"], -5)
            self.assertEqual(full["piled"], 2)
            self.assertEqual(view["samples"], manual["samples"])
            self.assertEqual(view["samples"], full["samples"])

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
        self.assertEqual((frame["count"], frame["pointCount"], sum(frame["histogram"])), (6, 6, 2))
        self.assertEqual((frame["piled"], frame["histogramPiled"]), (5, 4))
        self.assertEqual(len(frame["histogram"]), 256)
        self.doc["gates"] = [dict(id="positive", parent="All", x="FITC-A", y="PE-A",
                                   kind="rangeX", xScale="log10", bounds=[0, 2])]
        self.doc["focus"] = "positive"
        self.doc["scales"]["FITC-A"] = "logicle"
        self.doc["ranges"] = {"FITC-A": [20, 100]}
        frame = self.session.execute("render", self.doc)
        self.assertEqual((frame["count"], frame["pointCount"], sum(frame["histogram"])), (2, 2, 0))
        self.assertEqual(frame["histogramPiled"], 2)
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

    def test_link_color_ticks_match_rendered_values(self):
        keys, _ = reduction.select_rows(self.session, dict(indices=[0, 1], parent="All", limit=0))
        keys.tofile(self.root / "keys.u32")
        def link(channel):
            reply = reduction.link(self.session, self.doc, {"color": channel})
            rows = np.fromfile(self.root / "linked.f32", dtype="<f4").reshape(-1, 4)
            return reply["colorScale"], rows

        none, original = link("")
        self.assertIsNone(none)
        for channel, kind, ends in (("FITC-A","logicle",[-8,16]), ("FSC-A","linear",[10,60])):
            scale, rows = link(channel)
            self.assertEqual((scale["channel"],scale["scale"]), (channel,kind))
            np.testing.assert_allclose(np.array(scale["values"])[[0,-1]], ends, atol=1e-5)
            ticks = transform_axis(np.array(scale["values"]), kind)
            np.testing.assert_allclose(ticks, np.linspace(ticks[0],ticks[-1],5))
            inset = scale["inset"]
            col = reduction.gather(self.session, keys, [channel])[:,0]
            expected = inset + (col-ticks[0])/(ticks[-1]-ticks[0])*(1-2*inset)
            np.testing.assert_allclose(rows[:,2], expected, atol=1e-6)
            np.testing.assert_array_equal(rows[:,[0,1,3]], original[:,[0,1,3]])
        keys[[1,7]].tofile(self.root / "keys.u32")
        scale, rows = link("FITC-A")
        self.assertEqual(scale["values"], [0])
        np.testing.assert_allclose(rows[:,2], .5)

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

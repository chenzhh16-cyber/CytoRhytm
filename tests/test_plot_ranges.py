"""Native XY, histogram and append invariants against generated FCS only."""
import gc
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import flowio
import numpy as np

from engine import desktop


class PlotRangeTests(TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.session = desktop.Session(self.root)
        self.rng = np.random.default_rng(218)
        self.doc = dict(schema=2, paths=[], fingerprints=[], selected=0, mode="already",
                        gates=[], focus="All", scales={}, x="", y="", density=True)

    def tearDown(self):
        # Windows keeps a mapped .f32 file locked until all views are gone.
        # Drop the session and collect cycles before TemporaryDirectory cleanup.
        self.session = None
        gc.collect()

    def add(self, x, y, top=262144, reverse=False):
        path = self.root / f"{len(self.doc['paths'])}.fcs"
        names = ["FSC-A", "SSC-A"]
        rows = np.column_stack((x, y))
        if reverse:
            names.reverse()
            rows = rows[:, ::-1]
        with path.open("xb") as f:
            flowio.create_fcs(f, rows.ravel(), names, metadata_dict={"p1r":str(top), "p2r":str(top)})
        self.doc["paths"].append(str(path))

    def render(self, **edits):
        result = self.session.execute("render", self.doc if not edits else dict(self.doc, **edits))
        xy = np.fromfile(self.root/"points.f32", "<f4").reshape(-1, 2)
        self.assertEqual(len(xy), result["count"])
        self.assertEqual(np.any(xy < 0, axis=1).sum(), result["piled"])
        self.assertEqual(sum(result["histogram"]), (xy[:, 0] >= 0).sum())
        self.assertEqual(sum(result["histogram"])+result["histogramPiled"], len(xy))
        json.dumps(result, allow_nan=False)
        return result, xy

    def test_preloaded_panel_matches_regular_reads_across_blocks_and_channel_order(self):
        n = 530003
        self.doc.update(x="FSC-A",y="SSC-A")
        for reverse in (False, True):
            self.add(self.rng.uniform(-200, 200000, n), self.rng.normal(10000, 3000, n),
                     reverse=reverse)
        self.doc["gates"] = [dict(id="low",kind="rangeX",x="FSC-A",y="SSC-A",
                                  parent="All",bounds=[0,50000])]
        with patch("engine.fcs.LAZY_BYTES",1), patch("engine.fcs.MAP_BYTES",1), \
                patch("engine.desktop.SHARED_PANEL_BYTES",1), patch("engine.fcs._clone_file",return_value=False), \
                patch("engine.fcs.ram",return_value=8<<30), patch("engine.desktop.ram",return_value=8<<30):
            baseline = self.session
            expected = [self.render(), self.render(selected=1)]
            self.session = desktop.Session(self.root,gate_store=self.root)
            for i, (frame, points) in enumerate(expected):
                actual, xy = self.render(selected=i)
                self.assertEqual(actual["axes"], frame["axes"])
                self.assertEqual(actual["samples"], frame["samples"])
                np.testing.assert_array_equal(xy, points)
                np.testing.assert_array_equal(self.session.masks[i]["low"], baseline.masks[i]["low"])
            data = self.session.prepared[1].corrected
            np.testing.assert_array_equal(data.probe, data._source[desktop._probe_rows(n),:])
            np.testing.assert_array_equal(data.bounds, [data._source.min(axis=0), data._source.max(axis=0)])
            self.assertEqual(data[:,0].dtype, np.float64)
            self.assertFalse(data[:,0].flags.writeable)

    def test_small_mac_shares_axis_budget_on_append_and_stops_at_limit(self):
        # Scale down both the files and budget. Four panels fit in 3/32 of
        # memory, three prefetched pairs use over 1/16, and a fifth won't fit.
        memory = 176 << 20
        n = 530003
        self.session = desktop.Session(self.root, gate_store=self.root)
        with patch("engine.fcs.LAZY_BYTES",1), patch("engine.desktop.SHARED_PANEL_BYTES",1), \
                patch("engine.fcs.ram",return_value=memory), patch("engine.desktop.ram",return_value=memory):
            for i in range(5):
                self.add(self.rng.uniform(0,100000,n),self.rng.uniform(0,100000,n))
                result = self.session.execute("appendBatch" if i else "render",self.doc)
                self.doc["fingerprints"].append(result["samples"][0]["sha"])
                sizes = [p.sample.acquired.preload_bytes for p in self.session.prepared]
                self.assertEqual(sizes[-1], n*8 if 0 < i < 4 else 0)
                info = self.session.columns.cache_info()
                self.assertLessEqual(info.currsize,info.maxsize)
                self.assertEqual(info.maxsize,min(memory//16,memory//8-sum(sizes)))
            self.assertGreater(sum(sizes),memory//16)
            self.doc["gates"] = [dict(id="low",kind="rangeX",x="FSC-A",y="SSC-A",
                                      parent="All",bounds=[0,50000])]
            expected = desktop.Session(self.root).execute("summaries",self.doc)["samples"]
            self.assertEqual(self.session.gate_summaries(self.doc,[1,2,3,4]),expected[1:])

    def test_high_dynamic_scatter_preserves_gate_and_ceiling(self):
        x = np.geomspace(4e4, 2.8e6, 10000)
        x[-1200:] = 2**22
        x[:12] = -1e4
        y = self.rng.normal(4e5, 3e4, len(x))
        y[-1] = 2**22
        self.add(x, y, 2**22)
        frame, xy = self.render()
        self.assertEqual(frame["scales"], {"FSC-A":"linear","SSC-A":"linear"})
        self.assertIn("0", [tick["label"] for tick in frame["axes"][0]["ticks"]])
        self.assertLess(np.median(xy[:,0]), .2)
        frame, xy = self.render(scales={"FSC-A":"scatterAsinh","SSC-A":"linear"})
        self.assertEqual(frame["piled"], 1)  # The isolated Y spike, not the X plateau.
        self.assertEqual(xy[-1,1], -1)
        self.assertTrue(.25 < np.median(xy[:,0]) < .7)
        self.assertEqual(np.ptp(xy[-1200:,0]), 0.)
        self.assertLess(xy[-2,0], 1.)
        scale = frame["scales"]["FSC-A"]
        np.testing.assert_allclose(desktop.transform_axis(desktop.transform_axis(x,scale),scale,True), x)
        bounds = desktop.transform_axis(np.array([0., 5e5]), scale).tolist()
        gate = dict(id="low",kind="rangeX",x="FSC-A",y="SSC-A",xScale=scale,parent="All",bounds=bounds)
        expected = int(np.count_nonzero((x >= 0) & (x <= 5e5)))
        child, _ = self.render(gates=[gate],focus="low",scales=frame["scales"])
        self.assertEqual(child["count"], expected)
        switched, _ = self.render(gates=[gate],focus="low",scales={"FSC-A":"linear"})
        self.assertEqual(switched["count"], expected)
        self.assertEqual(switched["scales"]["FSC-A"], "linear")

    def test_tight_edges_recover_unsampled_extrema(self):
        n = 50000
        raw = self.rng.uniform(-100000, 500000, (n, 2)).astype(">f4")
        missing = np.setdiff1d(np.arange(n),desktop._probe_rows(n))
        raw[missing[0]] = [-145000, 550000]
        raw[missing[-1]] = [550000, -145000]
        from engine.fcs import ColumnMatrix, channel_bounds
        np.testing.assert_array_equal(channel_bounds(ColumnMatrix(raw, {})),
                                      [[-145000,-145000],[550000,550000]])
        self.add(*raw.T)
        frame, xy = self.render()
        self.assertEqual(frame["piled"], 0)
        margins = np.r_[xy.min(axis=0), 1-xy.max(axis=0)]
        self.assertTrue(((margins >= .018) & (margins <= .031)).all())

    def test_signed_rare_skewed_and_spikes(self):
        n = 52000
        x = self.rng.normal(425000, 30000, n)
        y = self.rng.normal(-18000, 8000, n)
        x[:52], y[:52] = 700000, 60000
        x[-1], y[-1] = 1e15, -1e14
        self.add(x, y, 65536)
        frame, xy = self.render()
        self.assertEqual(frame["piled"], 1)
        self.assertTrue(((0 < xy[:-1]) & (xy[:-1] < 1)).all())
        self.assertTrue((np.ptp(np.quantile(xy[:-1], [.05,.95],axis=0),axis=0) > .17).all())
        self.assertTrue(np.array_equal(self.session.prepared[0].corrected[:,0], x.astype("f4")))
        self.assertEqual(frame, self.render(density=False)[0])
        full, all_xy = self.render(fullRange=True)
        self.assertEqual(full["piled"], 0)
        self.assertTrue((all_xy >= 0).all())
        self.assertEqual(full["samples"], frame["samples"])
        self.assertGreater(frame["axes"][0]["rail"][-1], 1e14)
        self.assertGreater((np.array(frame["axes"][0]["rail"]) < 1e6).sum(), 90)

    def test_cached_panel_probe_matches_uncached_on_axis_switch(self):
        for reverse in (False, True):
            self.add(self.rng.normal(-300,1400,40000), self.rng.normal(3e5,9e4,40000), reverse=reverse)
        self.render()
        self.assertEqual(len(self.session.axis_probes), 2)
        for scale in ("log10","logicle","wide","asinh","scatterAsinh"):
            scales = {"FSC-A":scale,"SSC-A":scale}
            with patch("engine.desktop.gate_column", wraps=desktop.gate_column) as column:
                cached, _ = self.render(scales=scales)
                self.assertFalse(any("rows" in call.kwargs for call in column.call_args_list))
            with patch("engine.desktop.AXIS_PROBE_BYTES", 0):
                fresh = desktop.Session(self.root)
                uncached = fresh.execute("render",dict(self.doc,scales=scales))
                self.assertFalse(fresh.axis_probes)
                self.assertEqual(uncached["axes"],cached["axes"])
                self.assertEqual(uncached["piled"],cached["piled"])

    def test_batch_reordered_and_parent_plane_cache(self):
        n = 40000
        self.add(self.rng.normal(20000,3000,n),self.rng.normal(26000,4000,n),2**24)
        before = self.session.execute("render", self.doc, point_tokens=[])
        self.doc["fingerprints"] = [before["samples"][0]["sha"]]
        self.add(self.rng.normal(75000,3000,n),self.rng.normal(80000,4000,n),4096,reverse=True)
        with patch("engine.desktop._tube_limits", wraps=desktop._tube_limits) as probe:
            result = self.session.execute("appendBatch",self.doc)
            self.doc["fingerprints"].append(result["samples"][0]["sha"])
            after = self.session.execute("render",self.doc,point_tokens=[before["pointToken"]])
            self.assertNotEqual(after["pointToken"],before["pointToken"])
            self.assertGreater(after["axes"][0]["high"], before["axes"][0]["high"])
            other, _ = self.render(selected=1)
            self.assertLessEqual(max(after["piled"],other["piled"]), 2)
            for axis, ref, name in zip(other["axes"], after["axes"], ("FSC-A","SSC-A")):
                self.assertEqual([axis["minimum"],axis["maximum"]],result["autoLimits"][name])
                self.assertEqual([axis["low"],axis["high"]], [ref["low"],ref["high"]])
            self.assertEqual(probe.call_count,2)
            self.assertTrue(all(len(call.args[0])<=desktop.AXIS_PROBE for call in probe.call_args_list))
        gate = dict(id="narrow",kind="rangeX",x="FSC-A",y="SSC-A",parent="All",bounds=[19500,20500])
        child, _ = self.render(focus="narrow",gates=[gate])
        self.assertEqual(child["axes"],after["axes"])
        self.assertLess(child["count"], n//4)
        rebuilt = desktop.Session(self.root).execute("render", self.doc)
        self.assertEqual(rebuilt["axes"], after["axes"])

    def test_spectral_append_changes_logicle_view_not_gate_membership(self):
        x, y = "PE-Cy7-A", "BV711-A"
        def tube(name, values, markers, reverse=False):
            path = self.root / name
            order = [1, 0] if reverse else [0, 1]
            with path.open("xb") as stream:
                flowio.create_fcs(stream, values[:, order].ravel(), [[x,y][i] for i in order],
                                  [markers[i] for i in order], metadata_dict={"cyt":"Aurora"})
            return str(path)

        raw = self.rng.normal([350, -180], [850, 430], (80000, 2)).astype("f4")
        markers = ["CD11b", "CD11c"]
        name = "CD11b x CD11c"
        # L-shaped gate. Left of x = 0 only the top arm is included.
        zero = float(desktop.transform_axis(np.array([0.]), "logicle")[0])
        gate = dict(id=name, parent="All", kind="polygon", x=x, y=y,
                    vertices=[[-1,zero],[zero,zero],[zero,-1],[2,-1],[2,2],[-1,2]])
        self.doc.update(schema=3, mode="auto", x=x, y=y, gates=[gate], focus=name,
                        paths=[tube("first.fcs", raw, markers)], scales={x:"logicle", y:"logicle"})
        first, xy = self.render()
        self.assertEqual(first["samples"][0]["automatic"], "spectral")
        self.doc["fingerprints"] = [first["samples"][0]["sha"]]
        expected = (raw[:,0] >= 0) | (raw[:,1] >= 0)
        np.testing.assert_array_equal(self.session.masks[0][name], expected)
        bad = tube("conflict.fcs", raw, ["CD44", "CD62L"])
        with self.assertRaisesRegex(desktop.AnalysisError, "面板冲突"):
            self.session.execute("appendBatch", dict(self.doc, paths=self.doc["paths"]+[bad]))
        unchanged, same = self.render()
        self.assertEqual(unchanged, first)
        np.testing.assert_array_equal(same, xy)

        self.doc["paths"].append(tube("second.fcs", raw*100, markers, reverse=True))
        result = self.session.execute("appendBatch", self.doc)
        self.doc["fingerprints"].append(result["samples"][0]["sha"])
        after, moved = self.render()
        self.assertEqual(first["samples"][0], after["samples"][0])
        self.assertNotEqual(first["axes"], after["axes"])
        self.assertFalse(np.array_equal(moved, xy))
        self.assertEqual(after["piled"], 0)
        np.testing.assert_array_equal(self.session.prepared[0].corrected, raw)
        for i in (0, 1):
            np.testing.assert_array_equal(self.session.masks[i][name], expected)
        ranges = {key:[axis["minimum"], axis["maximum"]] for key,axis in zip((x,y),first["axes"])}
        _, fixed = self.render(ranges=ranges)
        np.testing.assert_array_equal(fixed, xy)

    def test_second_batch_with_different_dynamic_range_does_not_flatten_first(self):
        n = 25000
        for _ in range(2):
            self.add(self.rng.uniform(10000, 90000, n), self.rng.uniform(10000, 90000, n))
        before, pts = self.render()
        self.doc["fingerprints"] = [s["sha"] for s in before["samples"]]
        self.add(self.rng.uniform(1e6, 4e6, n), self.rng.uniform(20000, 70000, n), 2**22, reverse=True)
        batch = self.session.execute("appendBatch", self.doc)
        self.doc["fingerprints"].append(batch["samples"][0]["sha"])
        self.assertEqual(batch["tubeRanges"], ["FSC-A"])
        after, xy = self.render()
        self.assertEqual(after["axes"][0], dict(before["axes"][0], tubeRange=True))
        self.assertEqual(after["axes"][1], before["axes"][1])
        np.testing.assert_array_equal(pts, xy)
        other, other_xy = self.render(selected=2)
        self.assertGreater(np.ptp(other_xy[:, 0]), .6)
        self.assertEqual(other["piled"], 0)
        self.assertEqual(self.render()[0]["axes"], after["axes"])
        self.assertEqual(desktop.Session(self.root).execute("render", self.doc)["axes"], after["axes"])
        gate = dict(id="low", kind="rangeX", x="FSC-A", y="SSC-A", parent="All", bounds=[0, 20000])
        child, _ = self.render(gates=[gate], focus="low")
        self.assertEqual(child["axes"], after["axes"])
        manual, _ = self.render(gates=[gate], focus="low", ranges={"FSC-A":[0, 5e6]})
        self.assertEqual(manual["count"], child["count"])
        self.assertEqual(manual["axes"][0]["maximum"], 5e6)
        self.assertNotIn("tubeRange", manual["axes"][0])

    def test_append_isolated_scatter_spikes_do_not_flatten_other_tubes(self):
        n = 50000
        top = 2**22
        for _ in range(2):
            self.add(*self.rng.uniform(0, top, (2, n)), top)
        before, _ = self.render()
        self.doc["fingerprints"] = [s["sha"] for s in before["samples"]]
        # Both endpoints are always in the viewport probe. A spike on either
        # side is closer than twice the central 90% width on a broad scatter.
        x, y = self.rng.uniform(0, top, (2, n))
        x[[0,-1]] = 10000000
        y[0] = -5800000
        self.add(x, y, top, reverse=True)
        batch = self.session.execute("appendBatch", self.doc)
        self.doc["fingerprints"].append(batch["samples"][0]["sha"])
        self.assertGreater(batch["autoLimits"]["SSC-A"][0], -4e5)
        self.assertLess(batch["autoLimits"]["FSC-A"][1], 4.6e6)
        after, _ = self.render()
        self.assertEqual(before["samples"], after["samples"][:2])
        appended, xy = self.render(selected=2)
        for frame in (after, appended, self.render()[0]):
            for name, ax in zip(("FSC-A", "SSC-A"), frame["axes"]):
                self.assertEqual(batch["autoLimits"][name], [ax["minimum"], ax["maximum"]])
        self.assertEqual(appended["piled"], 2)
        self.assertEqual(xy[0,1], -1)
        self.assertEqual(appended["count"], n)
        gate = dict(id="negative", parent="All", kind="rangeY", x="FSC-A", y="SSC-A",
                    bounds=[-6e6, -5e6])
        child, _ = self.render(selected=2, gates=[gate], focus="negative")
        self.assertEqual(child["count"], 1)
        full, _ = self.render(selected=2, fullRange=True)
        self.assertEqual(full["piled"], 0)
        manual, _ = self.render(selected=2, ranges={"SSC-A":[-6e6,4.4e6]})
        self.assertEqual(manual["axes"][1]["minimum"], -6e6)
        fresh = desktop.Session(self.root).execute("render", self.doc)
        self.assertEqual(fresh["axes"], after["axes"])

    def test_scatter_extreme_with_support_outside_probe_stays_visible(self):
        n = 50000
        x, y = self.rng.uniform(0, 2**22, (2, n))
        missed = np.setdiff1d(np.arange(n), desktop._probe_rows(n))
        y[0] = -5800000
        y[missed[:20]] = -5750000
        self.add(x, y, 2**22)
        frame, _ = self.render()
        self.assertEqual(frame["piled"], 0)
        self.assertLess(frame["axes"][1]["minimum"], -5800000)
        # Excluded events cannot support a tail, even if the probe itself
        # (including row zero) stays unchanged.
        sha = frame["samples"][0]["sha"]
        self.doc["fingerprints"] = [sha]
        cleaned, _ = self.render(exclusions={sha:dict(intervals=[[2, int(missed[19])+1]])})
        self.assertGreater(cleaned["axes"][1]["minimum"], -4e5)
        self.assertEqual(cleaned["piled"], 1)
        self.assertEqual(self.render()[0]["axes"], frame["axes"])

    def test_cleaning_another_tube_invalidates_shared_view_only(self):
        n = 18000
        self.add(self.rng.normal(3e4,1e3,n),np.arange(n))
        values = self.rng.normal(3e4,1e3,n)
        values[10000:] = 1e9
        self.add(values,np.arange(n))
        original = self.session.execute("render", self.doc, point_tokens=[])
        self.doc["fingerprints"] = [s["sha"] for s in original["samples"]]
        extra = self.doc["fingerprints"][1]
        self.doc["exclusions"] = {extra:dict(intervals=[[10001,n]])}
        cleaned = self.session.execute("render", self.doc, point_tokens=[original["pointToken"]])
        self.assertNotEqual(cleaned["pointToken"],original["pointToken"])
        self.assertLess(cleaned["axes"][0]["maximum"], 50000)
        self.assertEqual(cleaned["samples"][0],original["samples"][0])
        self.assertEqual(cleaned["samples"][1]["stats"][0]["count"],10000)
        self.assertEqual(self.render(exclusions={})[0]["axes"], original["axes"])

    def test_focus_rows_follow_membership_across_switches_and_edits(self):
        self.add(np.arange(50000), np.arange(50000)[::-1])
        self.render()
        parent = dict(id="parent",parent="All",kind="rangeX",x="FSC-A",y="SSC-A",bounds=[1000,12000])
        leaf = dict(id="leaf",parent="parent",kind="rangeY",x="FSC-A",y="SSC-A",bounds=[30000,44000])
        self.render(gates=[parent],focus="parent")
        saved = self.session.focused_rows
        self.render(gates=[parent],focus="parent",x="SSC-A",y="FSC-A")
        self.assertIs(saved,self.session.focused_rows)
        self.render(gates=[parent,leaf],focus="leaf")
        old = self.session.focused_rows
        parent["bounds"] = [6000,17000]
        result, xy = self.render(gates=[parent,leaf],focus="leaf")
        self.assertIsNot(old[0],self.session.focused_rows[0])
        np.testing.assert_array_equal(self.session.focused_rows[1],np.arange(6000,17001))
        self.session = desktop.Session(self.root)
        reference, original = self.render(gates=[parent,leaf],focus="leaf")
        self.assertEqual(result,reference)
        np.testing.assert_array_equal(xy,original)

    def test_cached_signal_probes_and_large_transform_match_serial(self):
        for i in range(17):
            self.add(self.rng.normal(0,35000,34001),self.rng.normal(50000,4000,34001),reverse=i%2)
        self.render()
        changes = dict(scales={"FSC-A":"logicle","SSC-A":"wide"})
        with patch("engine.analysis.worker_budget",return_value=3):
            actual, xy = self.render(**changes)
        self.assertEqual(len(self.session._signal_probes(0,"SSC-A","wide")),17)
        self.session = desktop.Session(self.root)
        with patch.object(self.session,"_signal_probes",return_value={}):
            expected, origin = self.render(**changes)
        self.assertEqual(actual,expected)
        np.testing.assert_array_equal(xy,origin)

    def test_histogram_is_independent_of_y_and_includes_exact_edges(self):
        self.add(np.array([-1e10,0,1,2,3,1e10]),np.arange(6))
        self.render()
        view, xy = self.render(ranges={"FSC-A":[0,3], "SSC-A":[2,3]})
        self.assertEqual((view["histogram"][0],view["histogram"][-1]), (1,1))
        self.assertEqual((view["piled"],view["histogramPiled"]),(4,2))
        np.testing.assert_array_equal(xy[[0,1,4,5],0],[-1,0,1,-1])
        self.assertEqual(view["histogram"], self.render(ranges={"FSC-A":[0,3]})[0]["histogram"])
        swapped, _ = self.render(x="SSC-A",y="FSC-A",ranges={"FSC-A":[0,3]})
        self.assertEqual(sum(swapped["histogram"]),6)

    def test_log_nonpositive_constant_and_heavy_skew(self):
        n = 100000
        x = self.rng.lognormal(8,2.5,n)
        x[:9000] *= -1
        x[9000:12000] = 0
        self.add(x, np.zeros(n))
        self.render()
        for scale in ("logicle","wide","asinh","log10"):
            view, xy = self.render(scales={"FSC-A":scale,"SSC-A":"linear"})
            invalid = 12000 if scale == "log10" else 0
            self.assertTrue(invalid <= view["piled"] < invalid+100)
            self.assertTrue((xy[:invalid,0] == -1).all())
            self.assertTrue(((xy[:,1] > 0) & (xy[:,1] < 1)).all())
        all_invalid, xy = self.render(x="SSC-A",y="FSC-A",scales={"SSC-A":"log10"},fullRange=True)
        self.assertEqual(all_invalid["piled"],n)
        self.assertEqual(sum(all_invalid["histogram"]),0)
        self.assertTrue((xy[:,0] == -1).all())

    def test_wsp_saturation_does_not_create_peaks_or_change_membership(self):
        self.add(np.array([-1e8, -10, 0, 1, 100, 1e9]), np.arange(6))
        self.render()
        for scale, omitted in (("wsp:log:1:4",3), ("wsp:biex:262144:-10:4.41854:0",2)):
            gate = dict(id="floor",parent="All",kind="rangeX",x="FSC-A",y="SSC-A",
                        xScale=scale,bounds=[-1.,.01])
            view, xy = self.render(scales={"FSC-A":scale},gates=[gate],fullRange=True)
            self.assertEqual(view["histogramPiled"], omitted)
            self.assertEqual(xy[0,0], -1.)
            self.assertTrue(self.session.masks[0]["floor"][0])

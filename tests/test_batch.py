import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import numpy as np

from engine.desktop import Session, transform_axis
from engine.fcs import AnalysisError, read_sample
from engine.reduction import select_rows
from engine.run import run
from examples.make_samples import create, TRUTH
from examples.make_workbench import create as demo


def gate(name, bounds, parent="All"):
    return dict(id=name, parent=parent, kind="rangeX", x="FSC-A", y="SSC-A", bounds=bounds)


class BatchTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        create(self.root/"inputs")
        self.session = Session(self.root)
        self.paths = sorted(str(p) for p in (self.root/"inputs").glob("*.fcs"))
        self.doc = dict(schema=2, paths=self.paths, fingerprints=[], selected=0, mode="unmixed",
                        gates=[], focus="All", scales={}, x="", y="", density=True)
        self.frame = self.session.execute("render", self.doc)
        self.doc["fingerprints"] = [s["sha"] for s in self.frame["samples"]]
        self.residual = dict(detectors=["PE-A","FITC-A"], matrix=[[1,.25],[.125,1]])

    def stats(self, **kwargs):
        opts = dict(kind="statistics", indices=[0,1], features=["FITC-A"], parent="All")
        opts.update(kwargs)
        return self.session.dispatch(dict(protocol=2, command="report", project=self.doc, analysis=opts))

    def test_append_does_not_read_or_gate_existing_tubes_again(self):
        session = Session(self.root)
        first = dict(self.doc, paths=self.paths[:1], fingerprints=self.doc["fingerprints"][:1])
        session.execute("render", first)
        mask = session.masks[0]
        with patch("engine.desktop.read_sample", wraps=read_sample) as read:
            last = session.execute("append", self.doc)
            self.assertEqual(last, self.frame["samples"][1])
            self.assertEqual(read.call_count, 1)
            self.assertIs(session.masks[0],mask)
            with self.assertRaisesRegex(AnalysisError, "重复样本"):
                session.execute("append",dict(self.doc, paths=self.paths+self.paths[:1]))
            self.assertEqual(session.execute("render",self.doc)["count"], 6)
            self.assertEqual(read.call_count,1)

    def test_batch_append_returns_only_new_tubes_in_source_order(self):
        session = Session(self.root)
        seed = dict(self.doc, paths=self.paths[:1], fingerprints=self.doc["fingerprints"][:1])
        session.execute("render", seed)
        prior = session.masks[0]
        third = self.root / "third.fcs"
        third.write_bytes(Path(self.paths[1]).read_bytes() + b"padding")
        doc = dict(seed, paths=[self.paths[0], str(third), self.paths[1]])
        result = session.dispatch(dict(protocol=2, command="appendBatch", project=doc))
        self.assertEqual([s["file"] for s in result["samples"]], [third.name, Path(self.paths[1]).name])
        self.assertIs(session.masks[0], prior)
        self.assertEqual(result["samples"], Session(self.root).execute("render", doc)["samples"][1:])
        invalid = dict(doc, paths=[self.paths[0], str(third), self.paths[0]])
        with self.assertRaisesRegex(AnalysisError, "重复样本"):
            session.execute("appendBatch", invalid)
        self.assertEqual(result["samples"], session.execute("render", doc)["samples"][1:])

    def test_adjustment_preview_commit_reset_and_permutation(self):
        self.doc.update(schema=3,x="FITC-A",y="PE-A")
        before = self.session.prepared[0].corrected.copy()
        self.assertFalse(np.array_equal(before[:,2:4], TRUTH[:,2:4]))
        for i in range(2):
            doc = dict(self.doc, selected=i)
            result = self.session.matrix_preview(doc,self.residual)
            self.assertEqual(result["count"],6)
            preview = np.fromfile(self.root/"matrix.f32","<f4").reshape(2,2,-1)
            for j,axis in enumerate(result["axes"]):
                expected = transform_axis(TRUTH[:,3-j],"asinh")
                observed = preview[1,j]*(axis["high"]-axis["low"])+axis["low"]
                np.testing.assert_allclose(observed,expected,atol=1e-6)
            corrected = dict(doc,residual=self.residual)
            self.session.execute("render", corrected)
            p = self.session.prepared[i]
            np.testing.assert_allclose(p.corrected[:,self.session.panel.columns[i]][:,:4],TRUTH[:,:4])
            self.session.execute("render",doc)
            np.testing.assert_array_equal(self.session.prepared[0].corrected,before)
        signed = dict(self.residual,matrix=[[1,-.1],[0,1]])
        self.session.execute("render",dict(self.doc,residual=signed))
        np.testing.assert_allclose(self.session.prepared[0].corrected[:,2],before[:,2]+.1*before[:,3])
        for bad in (dict(signed,matrix=[[1,1],[1,1]]),dict(signed,matrix=[[1,0],[0,2]]),
                    dict(signed,detectors=["FSC-A","PE-A"]),dict(signed,matrix=[[1,0],[0]])):
            with self.assertRaises(AnalysisError):
                self.session.execute("render",dict(self.doc,residual=bad))

    def test_independent_gates_cli_and_absent_rows(self):
        self.doc.update(schema=3, gates=[gate("A",[10,30])],residual=self.residual)
        first = self.session.execute("render",self.doc)
        prior = self.session.masks[0]
        sha = self.doc["fingerprints"][1]
        self.doc["tubeGates"] = {sha:dict(gates=[gate("A",[30,40]),gate("Only",[35,55],"A")])}
        self.doc.update(selected=1,focus="Only")
        second = self.session.execute("render",self.doc)
        self.assertIs(prior,self.session.masks[0])
        self.assertEqual(first["samples"][1]["stats"][-1]["count"],3)
        self.assertEqual(second["count"],1)
        self.assertEqual(second["samples"][1]["stats"][1]["count"],2)
        self.assertEqual(self.stats(parent="Only")["rows"][0]["missing"],True)
        self.assertEqual(select_rows(self.session,dict(indices=[1],parent="Only",limit=0))[1],1)
        with self.assertRaises(AnalysisError):
            select_rows(self.session,dict(indices=[0,1],parent="Only",limit=0))
        self.session.execute("export",self.doc)
        target = self.root/"export"
        plan = json.loads((target/"plan.json").read_text())
        run(self.paths, output=self.root/"cli",plan=plan)
        for name in ("events.csv","statistics.csv"):
            self.assertEqual((target/name).read_bytes(),(self.root/"cli"/name).read_bytes())
        with (target/"events.csv").open(encoding="utf-8-sig") as stream:
            rows = list(csv.DictReader(stream))
        self.assertEqual([r["Only"] for r in rows],[""]*6+["0","0","0","1","0","0"])

    def test_overlap_methods_and_empty_denominators(self):
        self.doc["gates"] = [gate("A",[10,40]),gate("B",[30,50]),gate("C",[10,20],"A"),gate("E",[1,2])]
        rows = self.stats(features=[],methods=["pctReference","pctTarget","intersection"],reference="B",
                          populations=["A","C","E"])["rows"]
        self.assertEqual(len(rows),6)
        for a,c,e in [rows[:3],rows[3:]]:
            self.assertEqual((a["intersection"],a["refCount"]),(2,3))
            self.assertAlmostEqual(a["pctReference"],200/3)
            self.assertAlmostEqual(a["pctTarget"],50)
            self.assertEqual(c["pctParent"],50)
            self.assertAlmostEqual(c["pctGrand"],100/3)
            self.assertEqual(e["pctReference"],0)
            self.assertIsNone(e["pctTarget"])
        self.assertIsNone(self.stats(reference="E",methods=["pctReference"])["rows"][0]["pctReference"])
        for bad in (dict(methods=[]),dict(methods=["mean"],features=[]),dict(methods=["pctReference"]),
                    dict(percentile=110),dict(methods=["bogus"])):
            with self.assertRaises(AnalysisError):
                self.stats(**bad)

    def test_named_denominators_are_independent_and_ordered(self):
        self.doc["gates"] = [gate("A",[10,40]),gate("B",[30,50]),gate("C",[10,20],"A"),gate("E",[1,2])]
        self.doc["tubeGates"] = {self.doc["fingerprints"][1]:dict(gates=self.doc["gates"][:2])}
        options = dict(features=[],methods=["pctReference","pctTarget","intersection"],
                       reference="B",populations=["A","C"])
        a,c,b,d = self.stats(**options,additionalReferences=["C","E","All"])["rows"]
        self.assertAlmostEqual(a["pctReference"], 200/3)
        inside,empty,total = a["comparisons"]
        self.assertEqual((inside["pctReference"], inside["pctTarget"]), (100,50))
        self.assertIsNone(empty["pctReference"])
        self.assertEqual(empty["pctTarget"],0)
        self.assertAlmostEqual(total["pctReference"],400/6)
        self.assertEqual(b["comparisons"][0],dict(refMissing=True))
        self.assertTrue(d["missing"])
        self.assertNotIn("intersection",d["comparisons"][2])
        self.assertEqual(c["comparisons"][0]["pctReference"],100)
        reordered = self.stats(**options,additionalReferences=["All","C"])["rows"][0]
        self.assertEqual(reordered["comparisons"],[total,inside])
        for bad in (["B"],["All","All"],["absent"]):
            with self.assertRaises(AnalysisError):
                self.stats(**options,additionalReferences=bad)

    def test_full_statistics_and_graph_bins(self):
        self.doc["residual"] = self.residual
        result = self.stats(percentile=90)
        v = TRUTH[:,2]
        for r in result["rows"]:
            self.assertEqual(r["means"],[float(v.mean())])
            self.assertEqual(r["medians"],[float(np.median(v))])
            t = r["metrics"][0]
            self.assertAlmostEqual(t["sd"],v.std(ddof=1))
            self.assertAlmostEqual(t["cv"],100*v.std(ddof=1)/v.mean())
            self.assertAlmostEqual(t["robustSD"],(np.percentile(v,84.13)-np.percentile(v,15.87))/2)
            self.assertAlmostEqual(t["mad"],np.median(abs(v-np.median(v))))
            self.assertAlmostEqual(t["percentile"],np.percentile(v,90))
            self.assertTrue(np.isfinite(t["graphGeoMean"]))
        self.assertEqual(self.stats(methods=["mad"])["rows"][0]["metrics"],[{"mad":4.}])
        self.doc["gates"] = [gate("zero",[20,21])]
        one = self.stats(parent="zero")["rows"][0]["metrics"][0]
        self.assertIsNone(one["sd"])
        self.assertIsNone(one["cv"])
        self.assertIsNone(one["robustCV"])
        self.assertAlmostEqual(one["graphGeoMean"],one["mode"])

    def test_cleaning_retains_original_indices_and_drives_every_gate(self):
        self.doc.update(gates=[gate("A",[10,50]),gate("B",[20,40],"A")],x="Time")
        first = self.session.execute("render",self.doc)
        self.assertEqual(first["channels"][-1]["unit"],"s")
        self.assertEqual(first["channels"][-1]["role"],"time")
        data = self.session.dispatch(dict(protocol=2,command="acquisition",project=self.doc,color="FSC-A"))
        clock = np.fromfile(self.root/"acquisition.f64","<f8")
        np.testing.assert_allclose(clock,np.arange(1,7)/10)
        self.assertEqual(sum(data["counts"]),6)
        sha = self.doc["fingerprints"][0]
        self.doc["exclusions"] = {sha:dict(channel="Time",intervals=[[.19,.31],[.3,.41]])}
        result = self.session.execute("render",self.doc)
        self.assertEqual([s["count"] for s in result["samples"][0]["stats"]],[3,2,0])
        self.assertEqual(result["samples"][0]["acquired"],6)
        self.assertEqual(result["samples"][1],first["samples"][1])
        self.assertEqual(self.stats(features=[],methods=["count"],parent="B")["rows"][0]["count"],0)
        keys,_ = select_rows(self.session,dict(parent="All",indices=[0],limit=0))
        np.testing.assert_array_equal(keys[:,1],[0,4,5])
        self.session.execute("export",self.doc)
        with (self.root/"export"/"events.csv").open(encoding="utf-8-sig") as stream:
            rows = list(csv.DictReader(stream))
            self.assertEqual([r["All"] for r in rows[:6]],list("100011"))
        for bad in (dict(intervals=[[0,1]]),dict(channel="Time",intervals=[[1,0]])):
            with self.assertRaises(AnalysisError):
                self.session.execute("render",dict(self.doc,exclusions={sha:bad}))
        del self.doc["exclusions"]
        self.assertEqual(self.session.execute("render",self.doc),first)

    def test_event_index_is_never_seconds(self):
        doc = json.loads(demo(self.root/"demo",(4000,4000)).read_text())
        profile = self.session.dispatch(dict(protocol=2,command="acquisition",project=doc,color="Blue-A"))
        self.assertEqual((profile["channel"],profile["unit"],profile["low"],profile["high"]),(None,"index",1,4000))
        doc["exclusions"] = {doc["fingerprints"][0]:dict(intervals=[[1,100],[4000,4000]])}
        self.assertEqual(self.session.execute("render",doc)["count"],3899)

    def test_ranges_only_change_display(self):
        doc = json.loads(demo(self.root/"demo",(4000,4000)).read_text())
        doc.update(focus="Region A",x="Blue-A",y="Red-A")
        doc["scales"]["Blue-A"] = "wide"
        fit = self.session.execute("render",doc)
        full = self.session.execute("render",dict(doc, fullRange=True))
        for axis in fit["axes"]:
            self.assertEqual(len(axis["rail"]),129)
            self.assertTrue(np.all(np.diff(axis["rail"]) > 0))
            self.assertLessEqual(axis["rail"][0], axis["minimum"]+1e-6)
            self.assertGreaterEqual(axis["rail"][-1], axis["maximum"]-1e-6)
        self.assertEqual(fit["samples"],full["samples"])
        self.assertEqual(full["pointCount"],full["count"])
        self.assertEqual(fit["pointCount"],full["pointCount"])
        self.assertNotEqual(fit["axes"],full["axes"])
        self.assertEqual(full["piled"],0)

    def test_only_modified_tube_recomputes_and_matrix_invalidates_all(self):
        from engine.statistics import channel_stats
        self.doc["gates"] = [gate("A",[10,30])]
        with patch("engine.statistics.channel_stats", wraps=channel_stats) as calculate:
            first = self.stats(parent="A",methods=["median","mean"])
            self.assertEqual(calculate.call_count,2)
            sha = self.doc["fingerprints"][1]
            self.doc["tubeGates"] = {sha:dict(gates=[gate("A",[30,40])])}
            second = self.stats(parent="A",methods=["median","mean"])
            self.assertEqual(calculate.call_count,3)
            self.assertEqual(first["rows"][0],second["rows"][0])
            self.assertNotEqual(first["rows"][1],second["rows"][1])
            self.doc["residual"] = self.residual
            third = self.stats(parent="A",methods=["median","mean"])
            self.assertEqual(calculate.call_count,5)
            self.assertNotEqual(first["rows"][0],third["rows"][0])
            self.stats(parent="A",methods=["median","mean","cv"])
            self.assertEqual(calculate.call_count,7)

    def test_workbooks_preserve_names_types_and_empty_values(self):
        from xml.etree import ElementTree as et
        from zipfile import ZipFile
        from engine.workbooks import MAIN, sheet_names
        names = ["T/1","t:1","History","细胞"*30]
        ns = "{"+MAIN+"}"
        for i in range(len(names)):
            (self.root/f"table-{i}.csv").write_text("sample,population,count,median\n=1+1,A&B,3,-0.25\n002,missing,,\n")
        request = dict(project=self.doc, protocol=2, command="excel", sheets=names, separate=False)
        self.session.dispatch(request)
        with ZipFile(self.root/"excel"/"Statistics.xlsx") as z:
            self.assertIsNone(z.testzip())
            manifest = et.fromstring(z.read("xl/workbook.xml"))
            labels = [x.attrib["name"] for x in manifest.iter(ns+"sheet")]
            self.assertEqual(labels,list(sheet_names(names)))
            self.assertEqual(labels[:3],["T_1","t_1 (2)","History (2)"])
            self.assertLessEqual(len(labels[3]),31)
            sheet = et.fromstring(z.read("xl/worksheets/sheet1.xml"))
            self.assertEqual(list(sheet.iter(ns+"f")),[])
            cells = {x.attrib["r"]:x for x in sheet.iter(ns+"c")}
            self.assertEqual(cells["A2"].attrib["t"],"inlineStr")
            self.assertEqual(cells["D2"].find(ns+"v").text,"-0.25")
            self.assertNotIn("C3",cells)
        (self.root/"excel").rename(self.root/"merged")
        self.session.dispatch(dict(request,separate=True))
        separate = sorted((self.root/"excel").glob("*.xlsx"))
        self.assertEqual(len(separate),len(names))
        for i,path in enumerate(separate,1):
            with ZipFile(path) as z, ZipFile(self.root/"merged"/"Statistics.xlsx") as original:
                self.assertEqual(z.read("xl/worksheets/sheet1.xml"),original.read(f"xl/worksheets/sheet{i}.xml"))

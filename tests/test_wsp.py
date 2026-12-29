"""Synthetic tests of WSP import, no user or vendor data required."""
from pathlib import Path
import json
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

import numpy as np

from engine.desktop import Session, transform_axis
from engine.fcs import AnalysisError, read_sample
from engine.gates import _grid_polygon, _polygon, populations
from engine.wsp import import_workspace
from examples.make_samples import TRUTH, create


def tube(index, fname, upper, extra=""):
    return f"""
    <Sample>
      <DataSet sampleID="{index}" uri="file:/missing/{fname}"/>
      <t:spilloverMatrix prefix="Comp-" spectral="0">
        <d:parameters><d:parameter name="PE-A"/><d:parameter name="FITC-A"/></d:parameters>
        <t:spillover d:parameter="PE-A">
          <t:coefficient d:parameter="FITC-A" t:value="0.25"/>
          <t:coefficient d:parameter="PE-A" t:value="1"/>
        </t:spillover>
        <t:spillover d:parameter="FITC-A">
          <t:coefficient d:parameter="PE-A" t:value="0.125"/>
          <t:coefficient d:parameter="FITC-A" t:value="1"/>
        </t:spillover>
      </t:spilloverMatrix>
      <Transformations>
        <t:logicle t:T="262144" t:W="1" t:M="4.41854" t:A="0"><d:parameter name="FITC-A"/></t:logicle>
      </Transformations>
      <SampleNode name="{fname}" count="6" sampleID="{index}"><Subpopulations>
        <Population name="Cells" count="3"><Gate><g:RectangleGate>
          <g:dimension g:min="8" g:max="{upper}"><d:fcs-dimension d:name="FSC-A"/></g:dimension>
        </g:RectangleGate></Gate><Subpopulations>
          <Population name="Positive"><Gate><g:PolygonGate>
            <g:dimension><d:fcs-dimension d:name="Comp-FITC-A"/></g:dimension>
            <g:dimension><d:fcs-dimension d:name="Comp-PE-A"/></g:dimension>
            <g:vertex><g:coordinate d:value="0.5"/><g:coordinate d:value="-50"/></g:vertex>
            <g:vertex><g:coordinate d:value="50"/><g:coordinate d:value="-50"/></g:vertex>
            <g:vertex><g:coordinate d:value="20"/><g:coordinate d:value="100"/></g:vertex>
          </g:PolygonGate></Gate></Population>
          {extra}
        </Subpopulations></Population>
      </Subpopulations></SampleNode>
    </Sample>"""


class WorkspaceTest(TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.session = Session(self.base)
        create(self.base/"fcs")
        self.file = self.base/"gates.wsp"

    def workspace(self, body, version=""):
        self.file.write_text(f"""<Workspace flowJoVersion="{version}" xmlns:d="data" xmlns:g="gating" xmlns:t="transforms">
            <Groups><GroupNode name="Test"><Group><SampleRefs><SampleRef sampleID="1"/>
            </SampleRefs></Group></GroupNode></Groups><SampleList>{body}</SampleList></Workspace>""")
        return import_workspace(self.session,self.file,str(self.base/"fcs"))

    def test_read_only_compensation_per_tube_and_unresolved(self):
        result = self.workspace(tube(1,"a.fcs",32)+tube(2,"b.fcs",52)+tube(3,"absent.fcs",99))
        original = self.file.read_bytes()
        doc = result["document"]
        self.assertEqual(result["missing"],["absent.fcs"])
        self.assertEqual(result["warnings"],[])
        self.assertEqual(result["checked"],2)
        self.assertEqual(len(result["differences"]),1)
        self.assertEqual(doc["wspGroups"],{"Test":doc["fingerprints"][:1]})
        self.assertEqual(doc["histogramGateIDs"],["Cells"])
        self.assertIn(doc["fingerprints"][1],doc["tubeGates"])
        self.assertEqual(doc["gates"][1]["parent"],"Cells")
        for i in range(2):
            aligned = self.session.prepared[i].corrected[:,self.session.panel.columns[i]]
            np.testing.assert_allclose(aligned[:,:4],TRUTH[:,:4])
            self.assertEqual(self.session.masks[i]["Cells"].sum(),3+i*2)
            self.assertEqual(self.session.masks[i]["Positive"].sum(),1+i)
        self.session.execute("export",doc)
        self.assertEqual(self.file.read_bytes(),original)
        self.assertEqual(len(import_workspace(self.session,self.file)["missing"]),3)

    def test_unavailable_gate_is_reported_and_branch_excluded(self):
        extra = '<Population name="Unsupported"><Gate><BooleanGate/></Gate><Subpopulations><Population name="Descendant"/></Subpopulations></Population>'
        result = self.workspace(tube(1,"a.fcs",31,extra))
        self.assertIn("Unsupported",result["warnings"][0])
        self.assertEqual(set(self.session.masks[0]),{"All","Cells","Positive"})
        self.assertEqual(result["differences"],[])

    def test_one_read_per_file_and_no_recompute_after_swift_round_trip(self):
        body = tube(1,"a.fcs",32) + tube(2,"b.fcs",52)
        with (patch("engine.wsp.read_sample", wraps=read_sample) as read,
              patch("engine.desktop.read_sample", side_effect=AssertionError("duplicate FCS read"))):
            result = self.workspace(body)
            self.assertEqual(read.call_count, 2)
            original = self.session.masks
            # JSONEncoder writes 1.0 and 0.0 in Double arrays as 1 and 0.
            doc = json.loads(json.dumps(result["document"]),
                             parse_float=lambda t: int(float(t)) if float(t).is_integer() else float(t))
            self.session.execute("render", doc)
            self.assertIs(original[0], self.session.masks[0])
            self.assertIs(original[1], self.session.masks[1])
            self.assertEqual(self.workspace(body), result)
            self.assertEqual(read.call_count, 2)
            matrix = doc["wspMatrices"][doc["fingerprints"][0]]["matrix"]
            matrix[0][0] = True
            with self.assertRaises(AnalysisError):
                self.session.evaluate(doc)
            matrix[0][0] = 1
            matrix[0][1] = .125
            self.session.evaluate(doc)
            self.assertIsNot(original[0], self.session.masks[0])
            (self.base/"fcs"/"a.fcs").write_bytes(b"changed")
            changed = self.workspace(body)
            self.assertEqual(read.call_count, 3)
            self.assertEqual(len(changed["document"]["paths"]), 1)
            self.assertIn("skipped sample", changed["warnings"][0])

    def test_source_changed_during_import(self):
        def replace(path):
            sample = read_sample(path)
            path.write_bytes(b"changed")
            return sample
        with patch("engine.wsp.read_sample", side_effect=replace):
            with self.assertRaisesRegex(AnalysisError, "导入期间"):
                self.workspace(tube(1, "a.fcs", 32))
        self.assertIsNone(self.session.panel)

    def test_grid_lookup_matches_edge_test_including_out_of_range_cells(self):
        x, y = np.meshgrid(np.arange(-20, 36, .5), np.arange(-12, 33, .5))
        x, y = x.ravel(), y.ravel()
        for n in (16, 65536):
            for vertices in ([[-2,0],[12,0],[12,12],[8,4],[-2,12]],
                             [[0,0],[12,12],[12,0],[0,12]]):
                rule = dict(x="X", y="Y", vertices=vertices,
                            axis_transforms={k:dict(kind="identity") for k in "XY"},
                            wspGrid=dict(resolution=n, linear={k:[0,16] for k in "XY"}))
                def snap(values):
                    return np.floor(np.asarray(values) * n / 16 + .5)
                expected = _polygon(snap(x), snap(y), snap(vertices).tolist())
                np.testing.assert_array_equal(_grid_polygon(rule,x,y), expected)

    def test_scoped_children_match_whole_tube_in_source_row_order(self):
        self.workspace(tube(1,"a.fcs",32))
        prepared = self.session.prepared[0]
        parent, child = self.session.rules[0]
        sibling = dict(child, id="Sibling", vertices=[[0,-10],[1,-10],[1,20],[0,20]])
        for bounds in ([8,32], [35,55], [80,90], [0,100]):
            rules = [dict(parent, bounds=bounds), child, sibling]
            masks = populations(prepared, rules)
            for gate in rules[1:]:
                full = populations(prepared, [dict(gate, parent="All")])[gate["id"]]
                np.testing.assert_array_equal(masks[gate["id"]], masks["Cells"] & full)

    def test_untrusted_paths_and_xml(self):
        self.file.write_text('<!DOCTYPE foo [<!ENTITY bad "abc">]><Workspace/>')
        with self.assertRaises(AnalysisError):
            import_workspace(self.session,self.file)
        (self.base/"fcs"/"linked.fcs").symlink_to(self.base/"fcs"/"a.fcs")
        self.assertEqual(self.workspace(tube(1,"linked.fcs",80))["missing"],["linked.fcs"])
        create(self.base/"fcs"/"duplicates")
        self.assertNotIn("document",self.workspace(tube(1,"a.fcs",80)))

    def test_wsp_scales_roundtrip(self):
        values = np.array([-3.,0.,100.,1e4])
        for key in ["wsp:logicle:262144:1:4.41854:0","wsp:biex:262144:-10:4.41854:0","wsp:asinh:262144:4.5:0"]:
            plotted = transform_axis(values,key)
            self.assertTrue((np.diff(plotted) > 0).all())
            np.testing.assert_allclose(transform_axis(plotted,key,inverse=True),values,atol=1e-9)
        with self.assertRaises(AnalysisError):
            transform_axis(values,"wsp:biex:0:2:3:0")

    def test_grid_is_frozen_while_display_changes_and_counts_are_advisory(self):
        body = """<Sample><DataSet uri="a.fcs" sampleID="1"/>
        <Transformations>
          <linear minRange="0" maxRange="100"><parameter name="FSC-A"/></linear>
          <linear minRange="0" maxRange="100"><parameter name="SSC-A"/></linear>
        </Transformations>
        <SampleNode count="6"><Subpopulations>
          <Population name="Region" count="999"><Gate><PolygonGate gateResolution="5">
            <dimension><fcs-dimension name="FSC-A"/></dimension>
            <dimension><fcs-dimension name="SSC-A"/></dimension>
            <vertex><coordinate value="20"/><coordinate value="0"/></vertex>
            <vertex><coordinate value="40"/><coordinate value="0"/></vertex>
            <vertex><coordinate value="40"/><coordinate value="40"/></vertex>
            <vertex><coordinate value="20"/><coordinate value="40"/></vertex>
          </PolygonGate></Gate></Population>
        </Subpopulations></SampleNode></Sample>"""
        result = self.workspace(body)
        self.assertEqual(len(result["differences"]),1)
        doc = json.loads(json.dumps(result["document"]))
        self.assertEqual(doc["ranges"], {"FSC-A":[0,100], "SSC-A":[0,100]})
        frame = self.session.execute("render",doc)
        self.assertEqual((frame["axes"][0]["low"],frame["axes"][0]["high"]), (0,100))
        doc["scales"]["FSC-A"] = "asinh"
        self.session.evaluate(doc)
        # 10 -> 0.5 -> 1 and 50 -> 2.5 -> 3. Edges of the grid polygon count.
        np.testing.assert_array_equal(self.session.masks[0]["Region"],[1,1,1,1,0,0])
        doc["gates"][0].pop("wspGrid")
        self.session.evaluate(doc)
        np.testing.assert_array_equal(self.session.masks[0]["Region"],[0,1,1,1,0,0])
        self.assertIn("skipped branch",self.workspace(body.replace('Resolution="5"','Resolution="0"'))["warnings"][0])

    def test_time_basis_depends_on_workspace_version_and_survives_export(self):
        body = """<Sample><DataSet uri="a.fcs" sampleID="1"/>
        <Transformations><linear gain="0.02" minRange="0.2" maxRange="2.2">
          <parameter name="Time"/></linear></Transformations>
        <SampleNode count="6"><Subpopulations>
        <Population name="Times"><Gate><RectangleGate>
          <dimension min="0.201" max="0.9"><fcs-dimension name="Time"/></dimension>
        </RectangleGate></Gate></Population></Subpopulations></SampleNode></Sample>"""
        doc = self.workspace(body, "10.8.1")["document"]
        np.testing.assert_array_equal(self.session.masks[0]["Times"],[1,1,1,1,0,0])
        np.testing.assert_allclose(self.session.prepared[0].sample.acquired[:,-1], TRUTH[:,-1]*.01)
        axis = self.session.execute("render",doc)["axes"][0]
        self.assertEqual((axis["low"],axis["high"]), (.2,2.2))
        self.session.execute("export",doc)
        plan = json.loads((self.base/"export/plan.json").read_text())
        self.assertEqual(next(iter(plan["time_axes"].values()))["gain"],.02)
        self.workspace(body.replace("0.201","0.205"), "10.8.1")
        np.testing.assert_array_equal(self.session.masks[0]["Times"],[0,1,1,1,0,0])
        for version in ("10.9.0","10.10.0"):
            self.workspace(body,version)
            np.testing.assert_array_equal(self.session.masks[0]["Times"],[0,0,1,1,1,1])

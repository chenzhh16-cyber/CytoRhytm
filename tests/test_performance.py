"""Invariants for the interactive engine. Time is deliberately not an assertion."""
import copy
import json
import mmap
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import gates, som, statistics
from engine.cache import ColumnCache
from engine.clustering import ClusterInput, flowsom
from engine.desktop import Session
from engine.fcs import AnalysisError, read_sample
from examples.make_workbench import create


class IncrementalTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.doc = json.loads(create(self.folder/"data", (20101, 21315), with_time=True).read_text())
        self.doc["selected"] = 1
        self.doc["gates"] += [
            dict(id="child", parent="Region A", kind="rangeX", x="Blue-A", y="Red-A", bounds=[-.1,.6]),
            dict(id="leaf", parent="child", kind="ellipse", x="Red-A", y="Blue-A", bounds=[-.2,.7,-.2,.8]),
            dict(id="sibling", parent="Region A", kind="polygon", x="Blue-A", y="Red-A",
                 vertices=[[.01,-.1],[.8,.05],[.7,.8],[-.05,.55]])]
        self.s = Session(self.folder)
        self.s.execute("render",self.doc)

    def check_reference(self):
        for i, prepared in enumerate(self.s.prepared):
            expected = gates.populations(prepared, self.s.rules[i], exclusion=self.s.exclusions[i])
            self.assertEqual(list(expected), list(self.s.masks[i]))
            self.assertEqual(list(gates.statistics(expected, self.s.rules[i])), self.s.summaries[i])
            for k, mask in expected.items():
                np.testing.assert_array_equal(self.s.masks[i][k],mask)
                record = self.s.masks[i].records[k]
                self.assertEqual(record.bits.nbytes, (len(mask)+7)//8)

    def test_leaf_branch_and_rename_reuse(self):
        rules = self.doc["gates"]
        for index, expected in [(2,["leaf"]), (1,["child","leaf"]), (0,["Region A","child","leaf","sibling"])]:
            rules[index]["bounds"][0] += .07
            with patch("engine.gates._inside", wraps=gates._inside) as inside:
                self.s.execute("render",self.doc)
                self.assertCountEqual([a.args[0]["id"] for a in inside.call_args_list],expected*2)
            self.check_reference()
        rules[1]["id"] = rules[2]["parent"] = "renamed"
        with patch("engine.gates._inside", side_effect=AssertionError("recomputed rename")):
            self.s.execute("render",self.doc)
        self.check_reference()
        self.doc["exclusions"] = {self.doc["fingerprints"][1]:dict(channel="Time",intervals=[[0,.5]])}
        self.s.execute("render",self.doc)
        self.check_reference()

    def test_priority_and_failed_batch(self):
        saved = self.s.masks
        broken = copy.deepcopy(self.doc["gates"])
        broken[2]["bounds"][0] = 1.
        self.doc["tubeGates"] = {self.doc["fingerprints"][0]:dict(gates=broken)}
        self.doc["gates"][2]["bounds"][0] = .1
        with self.assertRaises(AnalysisError):
            self.s.execute("render", self.doc)
        self.assertIs(saved, self.s.masks)
        del self.doc["tubeGates"]
        with patch("engine.desktop.os.cpu_count", return_value=1), patch.object(self.s,"compute",wraps=self.s.compute) as compute:
            self.s.execute("render",self.doc)
            self.assertEqual([a.args[0] for a in compute.call_args_list], [1,0])
        self.check_reference()

    def test_stats_refresh_reference_and_ancestor(self):
        opts = dict(indices=[0,1],features=["Blue-A"],parent="Region A",allGates=True)
        stats = lambda session: statistics.summarize(session,opts,self.doc["scales"])
        stats(self.s)
        self.doc["gates"][2]["bounds"][0] += .3
        self.s.execute("render",self.doc)
        with patch("engine.statistics.channel_stats", wraps=statistics.channel_stats) as calculate:
            stats(self.s)
            self.assertEqual(calculate.call_count,2)
        opts.update(reference="leaf",additionalReferences=["sibling"])
        for index in (2,1,0):
            stats(self.s)
            self.doc["gates"][index]["bounds"][0] += .01
            self.s.execute("render",self.doc)
            fresh = Session(self.folder)
            fresh.execute("render",self.doc)
            self.assertEqual(stats(self.s),stats(fresh))

    def test_plane_token_requires_exact_view_and_client_ownership(self):
        path = self.folder/"points.f32"
        first = self.s.execute("render",self.doc,point_tokens=[])
        token = first["pointToken"]
        path.unlink()
        self.doc["gates"][2]["bounds"][0] = .4
        again = self.s.execute("render",self.doc,point_tokens=[token])
        self.assertFalse(path.exists())
        self.assertEqual(again["pointToken"],token)
        self.assertNotEqual(again["samples"],first["samples"])
        for params in [dict(selected=0),dict(focus="leaf"),dict(fullRange=True),
                       dict(x="Blue-A"),dict(ranges={"FSC-A":[0,1000]})]:
            out = self.s.execute("render",dict(self.doc,**params),point_tokens=[token])
            self.assertNotEqual(out["pointToken"],token)
            self.assertEqual(path.stat().st_size,8*out["pointCount"])
        self.assertNotEqual(self.s.execute("render",self.doc,point_tokens=[])["pointToken"],token)

    def test_mapped_values_with_timestep(self):
        with patch("engine.fcs.MAP_BYTES",1):
            for sample in self.s.panel.samples:
                mapped = read_sample(self.folder/"data"/sample.name)
                for name in ("raw","acquired"):
                    a,b = getattr(sample,name),getattr(mapped,name)
                    self.assertIsInstance(b.base,mmap.mmap)
                    self.assertFalse(b.flags.writeable)
                    self.assertEqual(a.tobytes(), b.tobytes())

    def test_channel_cache_bound(self):
        lookup = ColumnCache(lambda i,n,s: (np.arange(n,dtype=float),None),budget=8192)
        lookup.active = 2
        current = lookup(2,100,"asinh")
        for i in range(100):
            lookup(1,i,"logicle")
        self.assertIs(lookup(2,100,"asinh"),current)
        self.assertLessEqual(lookup.cache_info().currsize,8192)
        lookup(1,2000,"asinh")
        self.assertLessEqual(lookup.cache_info().currsize,8192)


class NativeTrainingTests(unittest.TestCase):
    @unittest.skipUnless(som.kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_native_som_exactly_matches_scipy(self):
        for n,d,side in [(1031,4,5),(2000,17,8),(1100,31,4)]:
            v=np.random.default_rng(n).standard_normal((n,d),dtype=np.float32)
            case=ClusterInput(None,v,np.arange(n),tuple(map(str,range(d))),4,5,42,side)
            with patch("engine.som.kernel",return_value=None):
                reference=flowsom(case)
            # A block with an ambiguous winner must legitimately use SciPy.
            # Check both execution of the fast path and the final mixed result.
            native = som.advance
            accepted = []
            def observe(*args):
                accepted.append(native(*args))
                return accepted[-1]
            with patch("engine.som.advance",side_effect=observe):
                result=flowsom(case)
            self.assertTrue(any(accepted))
            for key in ("labels","nodes","codes","distances","groups"):
                np.testing.assert_array_equal(getattr(reference,key),getattr(result,key))

    @unittest.skipUnless(som.kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_tie_has_no_partial_write(self):
        data=np.array([[0,0],[1,1]],dtype=np.float32)
        codes=np.array([[0,0],[1,1],[1,1],[2,2]],dtype=float)
        original=codes.copy()
        self.assertFalse(som.advance(data,codes,2,np.arange(2),0,2,0))
        np.testing.assert_array_equal(original,codes)

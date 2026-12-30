import base64
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import numpy as np
from scipy.spatial.distance import cdist

from engine.desktop import Session
from engine import clustering
from engine.fcs import AnalysisError
from engine.reduction import gather, select_rows, fit
from examples.make_workbench import create


class PopulationTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.doc = json.loads(create(self.folder/"test",(300,1400)).read_text())
        self.s = Session(self.folder)
        self.s.execute("render",self.doc)
        self.features = ["Blue-A","Red-A","Violet-A","Orange-A","Green-A","Yellow-A"]
        self.options = dict(kind="clusters",algorithm="flowsom",features=self.features,markers=self.features+["DNA-A"],
                            indices=[0,1],parent="All",perTube=400,seed=37,side=6,k=4,epochs=5)

    def group(self, **opts):
        result = self.s.dispatch(dict(protocol=2,project=self.doc,command="report",analysis={**self.options,**opts}))
        assignments = np.fromfile(self.folder/"clusters.u32",dtype="<u4").reshape(-1,3)
        return result,assignments

    def test_flowsom_modes(self):
        default, ids = self.group()
        self.assertEqual(default["backend"], "cytorhytm-online-som-consensus-v1")
        fast, _ = self.group(metaMode="fast")
        self.assertEqual(fast["backend"], "cytorhytm-online-som-average-v1")
        self.assertNotEqual(default["model"]["codes"], fast["model"]["codes"])
        explicit, again = self.group(metaMode="standard")
        np.testing.assert_array_equal(ids, again)
        self.assertEqual(default["model"], explicit["model"])
        with self.assertRaises(AnalysisError):
            self.group(metaMode="invalid")

    def test_fit_and_mapping(self):
        r,a = self.group(stability=True)
        self.assertEqual(r["training"],700)
        self.assertEqual(len(r["agreement"]),2)
        self.assertEqual(sum(r["nodeCounts"]),1700)
        self.assertEqual(len(r["edges"]),35)
        self.assertEqual([sum(t["sizes"]) for t in r["rows"]],[300,1400])
        b = r["model"]
        self.assertEqual(b["features"],self.features)
        z = (gather(self.s,a[:,:2],self.features)-b["offset"])/b["scale"]
        dist = cdist(z,b["codes"])
        nodes = np.fromfile(self.folder/"nodes.u16",dtype="<u2")
        np.testing.assert_array_equal(nodes,dist.argmin(axis=1))
        np.testing.assert_allclose(np.fromfile(self.folder/"distance.f32",dtype="<f4"),dist.min(1),atol=1e-5)
        np.testing.assert_array_equal(a[:,2],np.array(r["nodeGroups"])[nodes])
        self.assertTrue(all(not row or len(row)==7 for row in r["heat"]))
        np.testing.assert_array_equal(a,self.group(markers=self.features)[1])
        with patch("engine.clustering.flowsom",side_effect=AssertionError):
            alt,labels = self.group(k=7,prototype=b)
        self.assertEqual(alt["model"],b)
        np.testing.assert_array_equal(labels[:,:2],a[:,:2])
        np.testing.assert_array_equal(nodes,np.fromfile(self.folder/"nodes.u16",dtype="<u2"))
        self.assertEqual(self.group(indices=[1],prototype=b)[1].tolist(),a[300:].tolist())
        with self.assertRaises(AnalysisError):
            self.group(features=self.features[::-1],prototype=b)

    def test_cached_recut_matches_fresh_and_rechecks_inputs(self):
        model = self.group()[0]["model"]
        def recut(**updates):
            report, ids = self.group(k=7, prototype=model, **updates)
            return (report, ids.tobytes(), (self.folder/"nodes.u16").read_bytes(),
                    (self.folder/"distance.f32").read_bytes())

        with patch.object(clustering, "nearest", side_effect=AssertionError), \
                patch.object(clustering, "gather", side_effect=AssertionError):
            warm = recut()
        self.s.cluster_cache.clear()
        with patch.object(clustering, "ram", return_value=1):
            self.assertEqual(recut(), warm)
            self.assertIsNone(self.s.cluster_cache["nodes"])
            self.assertIsNone(self.s.cluster_cache["values"])
        self.assertEqual(recut(), warm)
        model["codes"][0][0] += 1
        with patch.object(clustering, "nearest", wraps=clustering.nearest) as assign:
            recut()
            self.assertTrue(assign.called)
        with patch.object(clustering, "gather", wraps=gather) as read:
            subset = recut(indices=[1])
            self.assertTrue(read.called)
        self.s.cluster_cache.clear()
        self.assertEqual(recut(indices=[1]), subset)

    def test_full_training_matrix_reuse_and_sampled_fit_isolation(self):
        self.group(algorithm="kmeans", perTube=0)
        with patch.object(clustering, "gather", side_effect=AssertionError):
            warm, ids = self.group(algorithm="kmeans", perTube=0, k=5, seed=64)
        self.s.cluster_cache.clear()
        fresh, expected = self.group(algorithm="kmeans", perTube=0, k=5, seed=64)
        self.assertEqual(warm, fresh)
        np.testing.assert_array_equal(ids, expected)
        self.group()
        with patch.object(clustering, "gather", wraps=gather) as read:
            self.group(perTube=0)
            self.assertTrue(read.called)

    def test_merged_labels_use_all_original_events(self):
        _, ids = self.group()
        for mapping in ([0, 1, 0, 2], [0, 0, 0, 0]):
            merged = ids.copy()
            merged[:, 2] = np.take(mapping, ids[:, 2])
            merged.tofile(self.folder/"assignments.u32")
            opts = dict(self.options, k=max(mapping)+1)
            result = self.s.dispatch(dict(protocol=2, command="markerHeatmap", project=self.doc, analysis=opts))
            values = gather(self.s, ids[:, :2], opts["markers"], transform="linear", dtype=float)
            for j, row in enumerate(result["markerMedians"]):
                members = values[merged[:, 2] == j]
                np.testing.assert_array_equal(row, np.median(members, axis=0) if len(members) else [])
        with self.assertRaises(AnalysisError):
            self.group(k=1)

    def test_pooled_linear_medians_and_legacy_assignments(self):
        for algorithm in ("kmeans", "flowsom"):
            with self.subTest(algorithm=algorithm):
                result, ids = self.group(algorithm=algorithm, transform="asinh")
                markers = self.options["markers"]
                raw = np.vstack([p.corrected[:, [p.sample.detectors.index(m) for m in markers]]
                                 for p in self.s.prepared])
                for j, row in enumerate(result["markerMedians"]):
                    members = raw[ids[:, 2] == j]
                    np.testing.assert_array_equal(row, np.median(members, axis=0) if len(members) else [])
                ids.tofile(self.folder/"assignments.u32")
                with patch("engine.clustering.cluster", side_effect=AssertionError):
                    recovered = self.s.dispatch(dict(protocol=2, command="markerMedians",
                                                     project=self.doc, analysis=self.options))
                    full = self.s.dispatch(dict(protocol=2, command="markerHeatmap", project=self.doc,
                                                analysis=dict(self.options, transform="asinh")))
                self.assertEqual(recovered["markerMedians"], result["markerMedians"])
                self.assertEqual(full["markerMedians"], recovered["markerMedians"])
                self.assertEqual(full["heat"], result["heat"])
                values = gather(self.s, ids[:, :2], markers, transform="asinh")
                low, high = np.percentile(values, [1, 99], axis=0)
                for j, row in enumerate(full["heat"]):
                    group = values[ids[:, 2] == j]
                    expected = np.clip((np.median(group, axis=0)-low)/(high-low), 0, 1) if len(group) else []
                    np.testing.assert_allclose(row, expected)

    def test_nonpositive_signal_empty_groups_and_row_validation(self):
        ids = np.array([[0,0,0], [0,2,0], [1,1,1], [1,3,1], [1,5,2]], dtype="<u4")
        def read():
            ids.tofile(self.folder/"assignments.u32")
            return self.s.dispatch(dict(protocol=2, command="markerMedians", project=self.doc,
                                        analysis=dict(self.options, markers=self.features[:2])))["markerMedians"]
        def column(tube, marker, scale):
            self.assertEqual(scale, "linear")
            data = np.zeros(6)
            if tube == 0:
                data[[0, 2]] = [-4, -2] if marker == self.features[0] else [-1, 1]
            else:
                data[[1, 3, 5]] = [-2, 0, -1] if marker == self.features[0] else [0.001, 0.003, 0.004]
            return data, None
        with patch.object(self.s, "columns", side_effect=column):
            self.assertEqual(read(), [[-3, 0], [-1, 0.002], [-1, 0.004], []])
            ids[4, 2] = 4
            with self.assertRaises(AnalysisError):
                read()
            ids[4] = [1, 2, 2]
            with self.assertRaises(AnalysisError):
                read()

    def test_umap_parameters_and_bounds(self):
        options=dict(self.options,limit=700,neighbors=23,epochs=451,minDist=.35,transform="asinh",standardize=False)
        with patch("engine.reduction.embed", return_value=(np.zeros((700,2)),.1)) as mock:
            r=fit(self.s,options)
        self.assertEqual(mock.call_args.kwargs,dict(neighbors=23,epochs=451,min_dist=.35,seed=37,
                                                  spread=1.,learning_rate=1.,negative_sample_rate=5))
        with patch("engine.reduction.embed", return_value=(np.zeros((700,2)),.1)) as legacy:
            fit(self.s,dict(options,learningRate=.1))
        self.assertEqual(legacy.call_args.kwargs["learning_rate"], .1)
        self.assertEqual(r["count"],700)
        keys,_=select_rows(self.s,options)
        self.assertEqual(np.bincount(keys[:,0]).tolist(),[300,400])
        np.testing.assert_equal(mock.call_args.args[0],gather(self.s,keys,self.features,transform="asinh"))
        for changes in (dict(perTube=10),dict(neighbors=700),dict(epochs=0),dict(minDist=-1),
                        dict(minDist=float("nan")),dict(seed=-1),dict(spread=.1),dict(learningRate=0),
                        dict(negativeSampleRate=0),dict(tubeLimits=[200,300])):
            with self.assertRaises(AnalysisError):
                fit(self.s,{**options,**changes})
        for changes in (dict(side=2,k=6),dict(perTube=1),dict(seed=True),dict(algorithm="invalid")):
            with self.assertRaises(AnalysisError):
                self.group(**changes)

    def test_custom_tube_counts(self):
        opts=dict(self.options,perTube=0,limit=0,tubeLimits=[0,201],spread=1.6,minDist=1.2,
                  learningRate=.8,negativeSampleRate=3)
        keys,available=select_rows(self.s,opts)
        self.assertEqual((available,len(keys)),(1700,201))
        self.assertTrue((keys[:,0]==1).all())
        with patch("engine.reduction.embed",return_value=(np.zeros((201,2)),.1)) as mock:
            fit(self.s,dict(opts,epochs=200))
        self.assertEqual(mock.call_args.kwargs,dict(neighbors=15,epochs=200,min_dist=1.2,
                                                   seed=37,spread=1.6,learning_rate=.8,negative_sample_rate=3))
        report,labels=self.group(**opts)
        self.assertEqual((report["training"],len(labels)),(201,1700))
        for limits in ([-1,250],[100],[False,25]):
            with self.assertRaises(AnalysisError):
                select_rows(self.s,dict(opts,tubeLimits=limits))

    def test_derived_population_roundtrip(self):
        r,a=self.group()
        selected = np.isin(a[:300,2],[0,2])
        sha=self.doc["fingerprints"][0]
        encoded=base64.b64encode(np.packbits(selected,bitorder="little")).decode()
        gate=dict(id="Combined",kind="membership",parent="All",members={sha:encoded},x="FSC-A",y="SSC-A")
        child=dict(id="Child",parent="Combined",kind="rangeX",x="FSC-A",y="SSC-A",bounds=[0,80000])
        self.doc["gates"] += [gate,child]
        self.s.execute("render",self.doc)
        np.testing.assert_array_equal(selected,self.s.masks[0]["Combined"])
        self.assertFalse((self.s.masks[0]["Child"] & ~selected).any())
        self.assertNotIn("Child",self.s.masks[1])
        self.assertNotIn("Combined",self.s.masks[1])
        # Display coordinates are a link into the document. Keep membership
        # and exported row flags independent of the embedding sample size.
        gate["embeddingID"]="22f80a30-62a2-48e8-a0e2-e1a3c127daab"
        self.s.execute("render",self.doc)
        np.testing.assert_array_equal(selected,self.s.masks[0]["Combined"])
        self.s.execute("export",self.doc)
        summary=self.s.dispatch(dict(protocol=2,project=self.doc,command="report",analysis=dict(
            kind="statistics",features=["Blue-A"],indices=[0,1],parent="Combined")))
        self.assertEqual(summary["rows"][0]["count"],int(selected.sum()))
        self.assertTrue(summary["rows"][1]["missing"])
        gate["members"]={sha:"AQ=="}
        with self.assertRaises(AnalysisError):
            self.s.execute("render",self.doc)

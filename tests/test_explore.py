import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import numpy as np

from engine.desktop import Session
from engine.explore import _cycle
from engine.fcs import AnalysisError
from examples.make_workbench import create


class ExplorationTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.session = Session(Path(folder.name))
        self.project = json.loads(create(Path(folder.name)/"test", (3000,4600)).read_text())

    def report(self,kind,**options):
        opts = dict(indices=[0,1],features=["Blue-A","Orange-A","Red-A"],parent="All",k=4)
        opts.update(options)
        return self.session.dispatch(dict(command="report",protocol=2,project=self.project,
                                          analysis=dict(opts,kind=kind)))

    def test_corrected_stats_ignore_visible_scale_and_column_order(self):
        self.project["ranges"] = {"FSC-A":[1,2]}
        rows = self.report("statistics",parent="Region A")["rows"]
        for row,sample,masks in zip(rows,self.session.prepared,self.session.masks):
            values = sample.corrected[masks["Region A"],sample.sample.detectors.index("Blue-A")]
            self.assertEqual(row["count"],len(values))
            self.assertAlmostEqual(row["means"][0],float(values.mean()))
            self.assertAlmostEqual(row["medians"][0],float(np.median(values)))

    def test_clusters_have_original_rows_and_per_tube_counts(self):
        report = self.report("clusters",parent="Region A")
        self.assertEqual(len(report["profiles"]),4)
        path = self.session.directory/"clusters.u32"
        ids = np.fromfile(path,dtype="<u4").reshape(-1,3)
        for i,row in enumerate(report["rows"]):
            rows = ids[ids[:,0] == i]
            np.testing.assert_array_equal(rows[:,1],np.flatnonzero(self.session.masks[i]["Region A"]))
            np.testing.assert_array_equal(np.bincount(rows[:,2],minlength=4),row["sizes"])
        self.report("clusters",parent="Region A")
        np.testing.assert_array_equal(np.fromfile(path,dtype="<u4").reshape(-1,3),ids)

    def test_cycle_requires_confirmation_and_rejects_one_peak(self):
        with self.assertRaises(AnalysisError):
            self.report("cycle",features=["DNA-A"])
        cycles = self.report("cycle",features=["DNA-A"],confirmed=True)["cycles"]
        for fit,target in zip(cycles,[[65,20,15],[45,30,25]]):
            self.assertTrue(fit["valid"])
            np.testing.assert_allclose(fit["fractions"],target,atol=5)
        self.assertFalse(_cycle(np.random.default_rng(43).normal(100,4,5000))["valid"])
        self.assertFalse(_cycle(np.ones(20))["valid"])

"""Frozen R 4.4.0 / FlowSOM 2.14.0 / ConsensusClusterPlus 1.70.0 fixtures."""
import unittest
from unittest.mock import patch
import numpy as np
from scipy.cluster.hierarchy import cut_tree, linkage

from engine.clustering import ClusterInput, flowsom
from engine.consensus import RRandom, consensus


class ConsensusTests(unittest.TestCase):
    def test_r_sampling(self):
        # set.seed(42); sample.int(n, size)
        np.testing.assert_array_equal(RRandom(42).sample(10, 9)+1, [1,5,10,8,2,4,6,9,7])
        np.testing.assert_array_equal(RRandom(42).sample(1234567, 8)+1,
            [1109989,54425,623844,1122938,1094784,964632,409956,859668])
        # Check that initialization and training share a stream across buffer refills.
        rng = RRandom(42)
        rng.sample(100, 95)
        split = np.concatenate([rng.rows(30000, 512) for _ in range(17)])
        rng = RRandom(42)
        rng.sample(100, 95)
        np.testing.assert_array_equal(split, rng.rows(30000, len(split)))

    def test_r_som_and_meta(self):
        # set.seed(37); a <- SOM(matrix(sin((1:288)^2)+cos(1:288), ncol=3),
        #                         xdim=4, ydim=4, rlen=3)
        # metaClustering_consensus(a$codes, k=12, seed=37)
        t = np.arange(1,289,dtype=float)
        x = (np.sin(t**2)+np.cos(t)).reshape(3,-1).T
        p = flowsom(ClusterInput(None,x,np.arange(96),(),12,3,37,4))
        np.testing.assert_allclose(p.codes[0], [-.694348183830641,-.266458469492871,.953440793782261],
                                   atol=1e-12, rtol=0)
        np.testing.assert_array_equal(p.nodes[:12]+1, [12,5,2,9,4,3,3,12,5,14,4,11])
        np.testing.assert_array_equal(p.groups+1, [1,1,2,3,1,4,5,6,7,8,9,10,11,11,12,9])
        direct = cut_tree(linkage(p.codes, method="average"), n_clusters=[12])[:,0]
        self.assertFalse(np.array_equal(direct, p.groups))

    def test_ties_and_tiny_grid(self):
        # metaClustering_consensus(matrix((1:48)%%7,ncol=3),5,seed=37)
        x = (np.arange(1,49)%7).reshape(3,-1).T
        np.testing.assert_array_equal(consensus(x,5,37)+1, [1,2,3,3,4,4,5,1,2,3,3,4,4,5,1,2])
        for n in (4,9,16):
            for k in (2,n-1,n):
                groups = consensus(np.zeros((n,2)),k,42)
                np.testing.assert_array_equal(np.unique(groups), np.arange(k))

    def test_legacy_fast_path(self):
        x = np.random.default_rng(15).standard_normal((512,5),dtype=np.float32)
        with patch("engine.clustering.consensus", side_effect=AssertionError):
            p = flowsom(ClusterInput(None,x,np.arange(len(x)),(),5,3,37,4,meta_mode="fast"))
        np.testing.assert_array_equal(p.groups, [0,0,1,1,2,2,1,1,3,3,4,4,3,3,4,4])
        np.testing.assert_array_equal(p.nodes[:12], [13,4,14,11,10,3,6,1,13,3,9,11])
        np.testing.assert_allclose(p.codes[0], [-1.1038555444370155,.7483112757510464,-.19835756933034077,
                                               -.9809041462053142,.18935577240860466], atol=1e-14, rtol=0)

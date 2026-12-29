"""Independent references from R 4.4.0, using the columns below."""
import json
from pathlib import Path
import tempfile
import unittest

from engine.desktop import Session
from engine.group_comparison import compare


A = [1, 2, 3, 4, 5]
B = [2, 5, 4, 8, 9]
C = [9, 6, 7, 10, 8]


class GroupComparisonTests(unittest.TestCase):
    def calculate(self, groups, paired=False, rank=False):
        result = compare(dict(groups=groups, paired=paired, rank=rank))
        json.dumps(result, allow_nan=False)
        return result

    def test_dispatch_no_fcs(self):
        with tempfile.TemporaryDirectory() as directory:
            session = Session(Path(directory))
            response = session.dispatch(dict(protocol=2, command="groupComparison", project={},
                                             toolInput=dict(groups=[A, B], paired=False, rank=False)))
            s = response["summaries"][0]
            self.assertEqual((s["n"], s["mean"], s["q1"], s["median"], s["q3"]), (5, 3, 2, 3, 4))
            # sd(A), sd(A)/sqrt(5), t.test(A)$conf.int
            self.assertAlmostEqual(s["sd"], 1.58113883008419, places=12)
            self.assertAlmostEqual(s["sem"], .70710678118655, places=12)
            self.assertAlmostEqual(s["low"], 1.03675683852244, places=9)
            self.assertAlmostEqual(s["high"], 4.96324316147756, places=9)
            self.assertFalse(list(Path(directory).iterdir()))

    def test_two_groups(self):
        # t.test / wilcox.test, two-sided
        for second, paired, rank, method, p in [
            (B, False, False, "welchT", .125619949196873),
            (B, True, False, "pairedT", .0185625645015605),
            (C, False, True, "mannWhitney", .00793650793650794),
            ([2, 4, 6, 8, 10], True, True, "wilcoxon", .0625)
        ]:
            test, = self.calculate([A, second], paired, rank)["tests"]
            self.assertEqual(test["method"], method)
            self.assertAlmostEqual(test["p"], p, places=12)
            self.assertNotIn("adjusted", test)

    def test_three_groups(self):
        # m <- cbind(A,B,C); y <- c(m); group <- gl(3,5); subject <- factor(rep(1:5,3))
        # oneway.test(y~group); anova(lm(y~subject+group)); kruskal.test(y,group); friedman.test(m)
        for paired, rank, method, stat, p in [
            (False, False, "welchANOVA", 11.50009139904, .00495173615503),
            (True, False, "repeated", 12.42384105960, .00351836612947),
            (False, True, "kruskal", 7.481801801802, .0237327126752),
            (True, True, "friedman", 8.4, .0149955768205)
        ]:
            overall, *pairs = self.calculate([A, B, C], paired, rank)["tests"]
            self.assertEqual(overall["method"], method)
            self.assertAlmostEqual(overall["statistic"], stat, places=9)
            self.assertAlmostEqual(overall["p"], p, places=12)
            self.assertNotIn("adjusted", overall)
            self.assertEqual(len(pairs), 3)
            if not paired and not rank:
                # p.adjust(combn(1:3,2,function(i) t.test(m[,i[1]],m[,i[2]])$p.value),"holm")
                for pair, expected in zip(pairs, [.251239898393746, .00315847738009962, .251239898393746]):
                    self.assertAlmostEqual(pair["adjusted"], expected, places=12)

    def test_sparse_missing_and_constant(self):
        result = self.calculate([[], [0], A])
        self.assertEqual(result["summaries"][0], {"n": 0})
        self.assertNotIn("sd", result["summaries"][1])
        self.assertTrue(all(t["issue"] == "small" for t in result["tests"]))
        tests = self.calculate([A, B, []])["tests"]
        self.assertAlmostEqual(tests[1]["adjusted"], tests[1]["p"] * 3)
        self.assertEqual(self.calculate([A, A], True, True)["tests"][0]["nonzero"], 0)
        for paired in (True, False):
            for rank in (True, False):
                overall = self.calculate([[1]*4]*3, paired, rank)["tests"][0]
                self.assertEqual(overall["issue"], "constant")
                self.assertNotIn("p", overall)
        with self.assertRaises(ValueError):
            self.calculate([A, B[:2]], True)
        with self.assertRaises(ValueError):
            self.calculate([A, [float("inf"), 0]])

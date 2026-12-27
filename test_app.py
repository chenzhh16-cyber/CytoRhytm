from itertools import permutations
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np
import pandas as pd
from streamlit.testing.v1 import AppTest

from cytometry import (
    CHANNELS, GATES, SAMPLES, Gate, Rule, compare, demo_events, gate_stats, hierarchy,
    load_gates, populations, quadrants, remove_branch, selection_rule, store_gates, values,
)
from plots import canvas, comparison_plot

AXES = ("CD4", "CD8", "Log", "Log")


class CytoRhytmTests(unittest.TestCase):
    def test_quadrants_and_basal_counts(self):
        for sample in SAMPLES:
            events = demo_events(sample)
            groups = populations(events, [])
            stats = gate_stats(groups, [])
            parent = len(events)
            for gate in GATES:
                part = groups[gate]
                self.assertEqual(stats.at[gate, "事件数"], len(part))
                self.assertAlmostEqual(stats.at[gate, "占父门 (%)"], 100 * len(part) / parent)
                parent = len(part)
                for x, y in permutations(CHANNELS, 2):
                    masks = quadrants(values(part, x, "Linear"), values(part, y, "Log"), 400, 2.5)
                    self.assertTrue((sum(masks.values()) == 1).all())

    def test_geometry_and_transforms(self):
        data = pd.DataFrame({"CD4": [0, 2.5, 5, 0], "CD8": [5, 2.5, 0, 0]})
        masks = quadrants(data["CD4"], data["CD8"], 2.5, 2.5)
        self.assertEqual([mask.idxmax() for mask in masks.values()], [0, 1, 2, 3])
        box = selection_rule(AXES, "box", {"box": [{"x": [3, 1], "y": [1, 3]}]})
        self.assertEqual(box.mask(data).tolist(), [False, True, False, False])
        poly = selection_rule(AXES, "lasso", {"lasso": [{"x": [1, 4, 4], "y": [2, 1, 5]}]})
        self.assertEqual(poly.mask(data).tolist(), [False, True, False, False])
        linear = Rule("CD4", "CD8", "Linear", "Log", "box", [[[100, 400], [1, 4]]])
        self.assertTrue(np.array_equal(linear.mask(data), box.mask(data)))
        self.assertIsNone(selection_rule(AXES, "box", {"box": []}))
        for render in ("散点", "密度热图"):
            for kind, mode in (("cross", "zoom"), ("box", "select"), ("lasso", "lasso")):
                fig, _ = canvas(data, AXES, kind, (2.5, 2.5), render, 4, 70)
                self.assertEqual(fig.layout.dragmode, mode)
                if render == "密度热图":
                    self.assertEqual(fig.data[0].z.sum(), 4)
                if kind != "cross":
                    self.assertEqual(len(fig.data[-1].x), 4)

    def test_nested_gate_comparison_and_storage(self):
        gates = [Gate("CD4+", "Live", Rule(*AXES, "Q3", [2.5, 2.5])),
                 Gate("框", "CD4+", Rule(*AXES, "box", [[[3, 4], [1, 2]]])),
                 Gate("其他", "All", Rule(*AXES, "Q2", [2, 2]))]
        with TemporaryDirectory() as folder:
            path = Path(folder) / "gates.json"
            store_gates(gates, path)
            self.assertEqual(load_gates(path), gates)
        self.assertEqual(remove_branch(gates, "CD4+"), [gates[2]])
        self.assertEqual(list(hierarchy(gates))[-2], ("框", "CD4+", 5))
        cohorts = {}
        for sample in SAMPLES:
            groups = populations(demo_events(sample), gates)
            cohorts[sample] = groups, gate_stats(groups, gates)
            self.assertTrue(groups["框"].index.isin(groups["CD4+"].index).all())
        summary = compare(cohorts, "框", "CD3")
        self.assertEqual(list(summary["组别"]), ["Control", "Control", "Treated", "Treated"])
        self.assertEqual(len(comparison_plot(summary, "CD3").data), 8)
        for i, sample in enumerate(SAMPLES):
            parts = cohorts[sample][0]
            self.assertAlmostEqual(summary.iloc[i]["占父门 (%)"], 100*len(parts["框"])/len(parts["CD4+"]))
            self.assertAlmostEqual(summary.iloc[i]["CD3 中位数"], np.median(10**parts["框"].CD3))

    def test_empty_population(self):
        gates = [Gate("empty", "Live", Rule(*AXES, "Q1", [0, 5])),
                 Gate("nested", "empty", Rule(*AXES, "Q3", [1, 2]))]
        groups = populations(demo_events(SAMPLES[0]), gates)
        stats = gate_stats(groups, gates)
        self.assertEqual(stats.at["empty", "占父门 (%)"], 0)
        self.assertTrue(np.isnan(stats.at["nested", "占父门 (%)"]))

    @patch("cytometry.load_gates", return_value=[])
    def test_controls(self, _):
        app = AppTest.from_file("app.py", default_timeout=15).run()
        self.assertFalse(app.exception)
        self.assertFalse(app.tabs)
        app.button(key="sample_PBMC-03").click().run()
        app.button(key="node_2").click().run()
        self.assertEqual(app.session_state.gate, "Singlets")
        app.selectbox(key="x").select("CD8").run()
        self.assertEqual(app.selectbox(key="y").value, "CD4")
        app.radio(key="sx").set_value("Linear").run()
        app.radio(key="mode").set_value("组间统计对比").run()
        app.radio(key="mode").set_value("圈门工作台").run()
        self.assertEqual(app.selectbox(key="x").value, "CD8")
        self.assertEqual(app.radio(key="sx").value, "Linear")
        app.button[0].click().run()
        self.assertEqual(app.session_state.sample, SAMPLES[0])
        self.assertEqual(app.session_state.gate, "Live")
        self.assertEqual(app.radio(key="sx").value, "Log")
        self.assertFalse(app.exception)
        self.assertFalse(app.warning)


if __name__ == "__main__":
    unittest.main()

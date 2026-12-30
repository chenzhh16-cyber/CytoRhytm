"""Invariants for the interactive engine. Time is deliberately not an assertion."""
import copy
import csv
import io
import json
import mmap
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from engine import cache, gates, som, statistics
from engine.cache import ColumnCache
from flowio import FlowData
from engine.clustering import ClusterInput, flowsom
from engine.desktop import Session
from engine.fcs import AnalysisError, read_sample
from engine.run import _export_masks, _write_events
from examples.make_workbench import create


class EventExportTests(unittest.TestCase):
    def test_csv_matches_original_at_digit_and_block_boundaries(self):
        for n in (0, 10, 101, 100001):
            rows = np.arange(n)
            masks = {"All": rows % 3 != 0, "B": rows % 7 == 0}
            actual, expected = io.StringIO(newline=""), io.StringIO(newline="")
            _write_events(actual, "s_123", masks, ["missing", "B", "last"])
            csv.writer(expected).writerows(
                ("s_123", j, int(masks["All"][j]), "", int(masks["B"][j]), "") for j in range(n))
            self.assertEqual(actual.getvalue(), expected.getvalue())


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

    def test_interactive_gate_edit_defers_other_tubes_even_on_plane_reuse(self):
        frame = self.s.execute("render",self.doc,point_tokens=[])
        token = frame["pointToken"]
        self.doc["gates"][1]["bounds"][0] += .06
        with patch.object(self.s,"compute",wraps=self.s.compute) as compute:
            result = self.s.execute("render",self.doc,point_tokens=[token],selected_only=True)
            self.assertEqual([a.args[0] for a in compute.call_args_list],[1])
            self.assertEqual(result["pointToken"],token)
            self.assertTrue(result["samples"][0]["pending"])
            self.assertEqual(result["samples"][0]["stats"],frame["samples"][0]["stats"][:1])
            self.assertNotIn("pending",result["samples"][1])
            self.assertNotEqual(result["samples"][1]["stats"],frame["samples"][1]["stats"])
            self.s.execute("preview",self.doc,dict(parent="All",kind="rangeX",x="FSC-A",
                           y="SSC-A",bounds=[10000,40000]),selected_only=True)
            self.assertTrue(all(a.args[0] == 1 for a in compute.call_args_list))
            self.doc["gates"][1]["bounds"][0] += .06
            self.doc["selected"] = 0
            compute.reset_mock()
            switched = self.s.execute("render",self.doc,selected_only=True)
            self.assertEqual([a.args[0] for a in compute.call_args_list],[0])
            self.assertNotIn("pending",switched["samples"][0])
            self.assertTrue(switched["samples"][1]["pending"])
            compute.reset_mock()
            merged = self.s.execute("summaries",self.doc,selected_only=True)
            self.assertEqual([a.args[0] for a in compute.call_args_list],[1])
        self.assertEqual(merged["samples"],Session(self.folder).execute("render",self.doc)["samples"])
        self.check_reference()

    def test_projection_priority_uses_actual_linked_tubes(self):
        self.doc["gates"][1]["bounds"][0] += .06
        self.doc["focus"] = "child"
        link = dict(protocol=2,command="link",project=self.doc)
        with patch.object(self.s,"compute",wraps=self.s.compute) as compute:
            np.array([[1,10],[1,21]],dtype="<u4").tofile(self.folder/"keys.u32")
            self.s.dispatch(link)
            self.assertEqual([a.args[0] for a in compute.call_args_list],[1])
            np.array([[0,10],[1,21]],dtype="<u4").tofile(self.folder/"keys.u32")
            self.s.dispatch(link)
            self.assertEqual([a.args[0] for a in compute.call_args_list],[1,0])
        self.check_reference()

    def test_priority_requires_unchanged_roots_and_full_requests_validate_all(self):
        self.doc["exclusions"] = {self.doc["fingerprints"][0]:dict(channel="Time",intervals=[[0,.5]])}
        result = self.s.execute("render",self.doc,selected_only=True)
        self.assertEqual(result["samples"],Session(self.folder).execute("render",self.doc)["samples"])
        broken = copy.deepcopy(self.doc["gates"])
        broken[2]["bounds"][0] = 1.
        self.doc["tubeGates"] = {self.doc["fingerprints"][0]:dict(gates=broken)}
        self.assertTrue(self.s.execute("render",self.doc,selected_only=True)["samples"][0]["pending"])
        for command in ("summaries","render"):
            with self.assertRaises(AnalysisError):
                self.s.execute(command,self.doc)

    def test_local_then_explicit_share_does_not_read_another_panel(self):
        selected = self.doc["fingerprints"][1]
        local = copy.deepcopy(self.doc["gates"])
        local[0]["bounds"][0] += .05
        self.doc["tubeGates"] = {selected:dict(gates=local)}
        before = self.s.summary(0)
        frame = self.s.execute("render",self.doc,selected_only=True)
        self.assertEqual(frame["samples"][0],before)
        self.assertNotIn("pending",frame["samples"][0])
        self.doc.pop("tubeGates")
        self.doc["gates"] = local
        frame = self.s.execute("render",self.doc,selected_only=True)
        self.assertTrue(frame["samples"][0]["pending"])
        active = self.s.masks[1]
        request = dict(self.doc,selected=0,focus="All")
        with patch("engine.desktop.read_sample",side_effect=AssertionError("cold panel")), \
                patch.object(self.s,"compute",wraps=self.s.compute) as compute:
            result = self.s.dispatch(dict(protocol=2,command="gateSummary",project=request))
            self.assertEqual(result,self.s.gate_summary(request))
            self.assertEqual([a.args[0] for a in compute.call_args_list],[0])
            self.assertIs(self.s.masks[1],active)
            self.assertEqual(self.s.columns.active,1)
            with self.assertRaises(AnalysisError):
                self.s.gate_summary(dict(request,fingerprints=list(reversed(request["fingerprints"]))))
            with self.assertRaises(AnalysisError):
                self.s.gate_summary(dict(request,paths=list(reversed(request["paths"]))))
        self.assertEqual(result,Session(self.folder).execute("summaries",self.doc)["samples"][0])
        self.check_reference()

    def test_batched_gate_summaries_validate_before_commit_and_preserve_order(self):
        self.doc["gates"][0]["bounds"][0] += .05
        local = copy.deepcopy(self.doc["gates"])
        local[0]["bounds"][0] += .02
        self.doc["tubeGates"] = {self.doc["fingerprints"][0]:dict(gates=local)}
        before = self.s.masks
        for invalid in ([True], [1,1], [], [0,1,2,3,4], [3]):
            with self.subTest(indices=invalid), self.assertRaises(AnalysisError):
                self.s.gate_summaries(self.doc,invalid)
        bad = copy.deepcopy(self.doc)
        bad["fingerprints"][1] = "0"*64
        with self.assertRaises(AnalysisError):
            self.s.gate_summaries(bad,[0,1])
        self.assertIs(self.s.masks,before)
        request = dict(protocol=2,command="gateSummaries",project=self.doc,toolInput=[1,0])
        actual = self.s.dispatch(request)["samples"]
        expected = Session(self.folder).execute("summaries",self.doc)["samples"]
        self.assertEqual(actual,expected[::-1])
        with patch.object(self.s,"_gate_batch",side_effect=AssertionError("recomputed batch")):
            self.assertEqual(self.s.dispatch(request)["samples"],actual)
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

    def test_export_reuses_only_matching_transforms_within_sample(self):
        sample = self.s.prepared[0]
        rules = [dict(self.s.rules[0][2], id=str(j), parent="All") for j in range(3)]
        rules[1] = dict(rules[1], axis_transforms={"Red-A": {"kind": "log10"}})
        rules[2] = dict(rules[2], parent="1")
        expected = gates.populations(sample, rules)
        with patch("engine.run.gate_column", wraps=gates.gate_column) as read:
            actual = _export_masks(sample, rules, None)
        for gate in expected:
            np.testing.assert_array_equal(actual[gate], expected[gate])
        self.assertEqual(read.call_count, 4)

    def test_shared_histograms_match_individual_gates_and_only_transform_once(self):
        opts = dict(indices=[0], features=["Blue-A", "Red-A"], parent="All", allGates=True)
        scales = {"Blue-A": "logicle", "Red-A": "wide"}
        self.doc["exclusions"] = {self.doc["fingerprints"][0]:dict(channel="Time",intervals=[[0,.5]])}
        self.s.evaluate(self.doc)
        with patch.object(statistics, "transform_axis", wraps=statistics.transform_axis) as transform:
            together = statistics.summarize(self.s, opts, scales)
        self.assertEqual(sum(len(call.args[0]) > 2 for call in transform.call_args_list), 2)
        self.s.stat_cache[0].clear()
        for row in together["rows"]:
            single = dict(opts, allGates=False, parent=row["gate"])
            self.assertEqual(statistics.summarize(self.s, single, scales)["rows"], [row])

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

    def test_multiblock_single_store(self):
        from engine import fcs
        doc = json.loads(create(self.folder/"large", (115000,), with_time=True).read_text())
        path = Path(doc["paths"][0])
        expected = FlowData(path)
        with patch("engine.fcs.MAP_BYTES", 1), patch("engine.fcs.backing_store", wraps=fcs.backing_store) as store:
            sample = read_sample(path)
        self.assertEqual(store.call_count, 1)
        self.assertEqual(sample.fingerprint, doc["fingerprints"][0])
        np.testing.assert_array_equal(sample.raw, expected.as_array(False))
        np.testing.assert_array_equal(sample.acquired, expected.as_array(True))

    def test_child_subset_cached_columns_and_time_edge(self):
        parent = dict(id="tiny", kind="rangeX", x="Time", y="SSC-A", bounds=[.001, .0105])
        child = dict(id="subset", parent="tiny", kind="rectangle", x="Blue-A", y="Red-A",
                     bounds=[-1., .6, -1., .6])
        edge = dict(id="clock", parent="tiny", kind="rangeX", x="Time", y="SSC-A",
                    wspTimeEdge=True, bounds=[0., .005])
        doc = dict(self.doc, gates=[parent, child, edge])
        self.s.columns(1, "Blue-A", "logicle")
        with patch("engine.gates._inside", wraps=gates._inside) as inside, \
             patch("engine.gates.gate_column", wraps=gates.gate_column) as transform:
            self.s.execute("render", doc)
        lengths = [(c.args[0]["id"], len(c.args[1])) for c in inside.call_args_list]
        self.assertEqual(lengths.count(("subset", 10)), 2)
        self.assertIn(("clock", 21315), lengths)
        self.assertFalse(any(c.args[0] is self.s.prepared[1] and c.args[1] == "Blue-A"
                             for c in transform.call_args_list))
        for i, prepared in enumerate(self.s.prepared):
            full = gates.populations(prepared, [dict(self.s.rules[i][1],parent="All")])
            np.testing.assert_array_equal(self.s.masks[i]["subset"], full["subset"] & self.s.masks[i]["tiny"])

    def test_shared_masks_reuse_by_lineage_and_fail_closed(self):
        store = self.folder / "shared"
        store.mkdir()
        source = Session(self.folder, gate_store=store)
        source.execute("summaries", self.doc)
        def read():
            return Session(self.folder, gate_store=store).analysis_view(self.doc, [1], "leaf")
        with patch("engine.gates._inside", wraps=gates._inside) as call:
            self.doc["gates"][-1]["vertices"][0][0] = .05
            view = read()
            call.assert_not_called()
            np.testing.assert_array_equal(view.masks[1]["leaf"], self.s.masks[1]["leaf"])
            self.doc["gates"][1]["bounds"][1] = .45
            view = read()
            self.assertEqual([c.args[0]["id"] for c in call.call_args_list], ["child", "leaf"])
        self.s.execute("summaries", self.doc)
        np.testing.assert_array_equal(view.masks[1]["leaf"], self.s.masks[1]["leaf"])
        path = store / (self.doc["fingerprints"][1] + ".masks")
        data = path.read_bytes()
        path.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        with patch("engine.gates._inside", wraps=gates._inside) as call:
            np.testing.assert_array_equal(read().masks[1]["leaf"], self.s.masks[1]["leaf"])
            self.assertEqual(call.call_count, 3)
        path.write_bytes(data)
        self.doc["mode"] = "raw"
        with patch("engine.gates._inside", wraps=gates._inside) as call:
            read()
            self.assertEqual(call.call_count, 3)

    def test_reopen_reuses_saved_counts_and_masks_after_rename(self):
        store = self.folder / "saved"
        store.mkdir()
        Session(self.folder, gate_store=store).execute("summaries", self.doc)
        self.doc["gates"][1]["id"] = "renamed"
        self.doc["gates"][2]["parent"] = "renamed"
        with patch("engine.gates._inside", side_effect=AssertionError("gate recomputed")), \
             patch("engine.cache.np.bitwise_count", side_effect=AssertionError("count recomputed")):
            self.s = Session(self.folder, gate_store=store)
            self.s.execute("summaries", self.doc)
        self.check_reference()
        self.doc["gates"][1]["bounds"][1] = .38
        with patch("engine.gates._inside", wraps=gates._inside) as calls:
            self.s = Session(self.folder, gate_store=store)
            self.s.execute("summaries", self.doc)
        self.assertCountEqual([call.args[0]["id"] for call in calls.call_args_list],
                              ["renamed", "leaf"] * 2)
        self.check_reference()

    def test_reopen_isolates_tube_edits_and_cleaning(self):
        store = self.folder / "saved"
        store.mkdir()
        def reopen():
            self.s = Session(self.folder, gate_store=store)
            with patch("engine.gates._inside", wraps=gates._inside) as calls:
                self.s.execute("summaries", self.doc)
            self.check_reference()
            return [call.args[0]["id"] for call in calls.call_args_list]

        first, second = self.doc["fingerprints"]
        reopen()
        isolated = copy.deepcopy(self.doc["gates"])
        isolated[1]["bounds"][1] = .41
        self.doc["tubeGates"] = {first: dict(gates=isolated)}
        self.assertEqual(reopen(), ["child", "leaf"])
        self.doc["exclusions"] = {second: dict(channel="Time", intervals=[[0,.5]])}
        self.assertEqual(reopen(), ["Region A", "child", "leaf", "sibling"])
        self.assertEqual(reopen(), [])
        with patch.object(cache.GateSnapshot, "limit", 32):
            self.assertEqual(len(reopen()), 8)

    def test_parallel_logicle_matches_reference(self):
        from engine.analysis import logicle_column
        from flowutils import transforms
        from concurrent.futures import ThreadPoolExecutor
        raw = self.s.prepared[1].corrected
        def check(i):
            values = raw[::2, i]
            before = values.copy()
            w = .5 if i % 2 else 1.25
            actual = logicle_column(values, 262144., w, 4.5, 0.)
            np.testing.assert_array_equal(actual, transforms.logicle(values, None, w=w))
            np.testing.assert_array_equal(values, before)
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(check, range(raw.shape[1])))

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
        lookup.resize(4608)
        self.assertLessEqual(lookup.cache_info().currsize,4608)
        self.assertIs(lookup(2,100,"asinh"),current)
        lookup.resize(0)
        self.assertEqual(lookup.cache_info().currsize,0)


class ChannelBudgetTests(unittest.TestCase):
    def test_memory_and_job_limits_still_apply_on_larger_chips(self):
        with patch.object(cache, "column_workers", return_value=8), \
                patch.object(cache.os, "cpu_count", return_value=10), \
                patch.object(cache, "ram", return_value=16 << 30):
            self.assertEqual(cache.worker_budget(100_000, 29, transforms=True), 8)
            self.assertEqual(cache.worker_budget(100_000, 29), 6)
            self.assertEqual(cache.worker_budget(100_000, 3, transforms=True), 3)
            self.assertEqual(cache.worker_budget(8_000_000, 29, transforms=True), 2)


class NativeTrainingTests(unittest.TestCase):
    @unittest.skipUnless(som._sums_kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_native_profile_sums_keep_order_and_reject_invalid_input(self):
        rng = np.random.default_rng(42)
        values = rng.standard_normal((5003, 29), dtype=np.float32)
        labels = rng.integers(0, 9, size=len(values), dtype=np.uint8)
        totals = rng.normal(size=(10, 29))
        expected = totals.copy()
        for rows in (slice(0, 101), slice(101, None)):
            bins = np.r_[np.arange(10), labels[rows]]
            for j in range(29):
                expected[:, j] = np.bincount(bins, weights=np.r_[expected[:, j], values[rows, j]])
            self.assertTrue(som.accumulate(values[rows], labels[rows], totals))
            np.testing.assert_array_equal(totals, expected)
        self.assertFalse(som.accumulate(values[::-1], labels, totals))
        self.assertFalse(som.accumulate(values, labels.astype(np.int32), totals))
        labels[-1] = 10
        self.assertFalse(som.accumulate(values, labels, totals))
        np.testing.assert_array_equal(totals, expected)

    @unittest.skipUnless(som.kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_native_fast_som_exactly_matches_scipy(self):
        for n,d,side in [(1031,4,5),(2000,17,8),(1100,31,4),(1041,29,10),(1041,44,20)]:
            v=np.random.default_rng(n).standard_normal((n,d),dtype=np.float32)
            case=ClusterInput(None,v,np.arange(n),tuple(map(str,range(d))),4,5,42,side,meta_mode="fast")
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
    def test_standard_som_rounded_tie_and_terminal_update(self):
        # Squared distances differ, yet both round to 1 after sqrt.
        # The first code must win, even for label-only stability repeats.
        from engine.clustering import nearest
        values = np.zeros((1, 2), dtype=np.float32)
        codes = np.array([[1, 2**-26], [1, 0], [2, 0], [3, 0]], dtype=np.float64)
        for want in [True, False]:
            ids, distances = nearest(values, codes, standard=True, return_distances=want)
            self.assertEqual(ids.tolist(), [0])
            if want:
                self.assertEqual(distances.tolist(), [1.0])
        schedule = np.zeros(3, dtype=np.float64)
        self.assertTrue(som.advance(values, codes, 2, [0], 10, 10, 0, schedule))
        self.assertEqual(codes[0, 0], 0.99)
        self.assertEqual(codes[1, 0], 1.0)
        self.assertFalse(som.resolve_standard(values, codes, np.array([4], np.int32), [], None))

    @unittest.skipUnless(som.kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_standard_som_fused_update_and_distance(self):
        # Both examples change by at least one ulp if multiplication and
        # addition round separately. Use exact binary64 expectations.
        x = np.array([[-10]], dtype=np.float32)
        codes = np.array([[0.3], [2], [3], [4]], dtype=np.float64)
        self.assertTrue(som.advance(x, codes, 2, [0], 0, 10, 0, np.zeros(3)))
        self.assertEqual(codes[0, 0].hex(), "-0x1.b851eb851eb88p-3")
        distances = np.empty(1)
        self.assertTrue(som.resolve_standard(np.zeros((1, 2), np.float32),
                                             np.array([[0.1, 0.4]]), np.zeros(1, np.int32),
                                             [], distances))
        self.assertEqual(distances[0].hex(), "0x1.a634bd77fe1a5p-2")

    @unittest.skipUnless(som.kernel(), "Build the optional SOM library with bash macos/build-som.sh")
    def test_tie_has_no_partial_write(self):
        data=np.array([[0,0],[1,1]],dtype=np.float32)
        codes=np.array([[0,0],[1,1],[1,1],[2,2]],dtype=float)
        original=codes.copy()
        self.assertFalse(som.advance(data,codes,2,np.arange(2),0,2,0))
        np.testing.assert_array_equal(original,codes)

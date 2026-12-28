"""Local desktop worker. One project per process, one request per JSON line."""
from dataclasses import dataclass, field
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
from copy import deepcopy
from uuid import uuid4
import os
import weakref
from functools import lru_cache
import json
from pathlib import Path
import sys
from time import monotonic

import numpy as np
from flowutils import transforms

from .cache import ColumnCache, GateSnapshot, config_key as _config_key, ram, worker_budget
from .analysis import prepare, _compensate, adjust, logicle_column
from .fcs import AnalysisError, align, read_sample
from .gates import gate_column, populations, statistics
from .run import run, _unique_keys

PROTOCOL = 2
# Keep the ordinary importer for small projects, including WSP and appends.
SHARED_PANEL_BYTES = 256 << 20
COMPENSATION = {
    "unmixed": {"state": "compensated"},
    "already": {"state": "compensated"},
    "embedded": {"state": "uncompensated", "source": "embedded"},
    "raw": {"state": "uncompensated", "source": "none"},
}
LOGICLE = dict(t=262144.0, m=4.5, w=0.5, a=0.0)
COFACTOR = 150.0
HISTOGRAM_BINS = 256


SCALES = {
    "linear": dict(kind="identity"),
    "log10": dict(kind="log10"),
    "logicle": dict(kind="logicle", **LOGICLE),
    "wide": dict(kind="logicle", **dict(LOGICLE, w=1.25)),
    "asinh": dict(kind="asinh", cofactor=COFACTOR),
}


def scale_rule(scale):
    if scale in SCALES:
        return SCALES[scale]
    if isinstance(scale,str) and scale.startswith("wsp:"):
        from .wsp_scales import parameters
        parameters(scale)
        return dict(kind="wsp",key=scale)
    raise AnalysisError(f"未知坐标变换 {scale}")


def gate_rule(gate, scales):
    rule = dict(gate)
    rule.pop("quadrantGroup", None)
    # The embedding controls the viewer only. A sampled UMAP must never
    # redefine membership of a full-data population.
    rule.pop("embeddingID", None)
    transforms = {}
    for key in ("x", "y"):
        name = rule[key]
        scale = rule.pop(key + "Scale", None) or scales.get(name, "linear")
        if (key, rule["kind"]) not in (("x", "rangeY"), ("y", "rangeX")):
            transforms[name] = scale_rule(scale)
    rule["axis_transforms"] = transforms
    return rule


def plan_for(project, detectors):
    if project["mode"] not in COMPENSATION:
        raise AnalysisError("请选择数据的补偿状态")
    scales = project["scales"]
    if not isinstance(scales, dict) or not scales.keys() <= set(detectors):
        raise AnalysisError("项目中的通道设置与 FCS 不一致")
    for scale in scales.values():
        scale_rule(scale)
    # Each gate carries the transforms used when drawn. Display changes must never
    # recalculate an existing gate under a different coordinate system.
    base = COMPENSATION[project["mode"]].copy()
    if "residual" in project:
        base["residual"] = project["residual"]
    plan = dict(compensation=base, transforms={},
                gates=[gate_rule(g, scales) for g in project["gates"]])
    exclusions = project.get("exclusions", {})
    if exclusions:
        if not isinstance(exclusions,dict) or not exclusions.keys() <= set(project["fingerprints"]):
            raise AnalysisError("清洗规则与样本不一致")
        plan["exclusions"] = {"s_"+sha[:20]:spec for sha,spec in exclusions.items()}
    clocks = project.get("wspTime", {})
    if clocks:
        if not isinstance(clocks,dict) or not clocks.keys() <= set(project["fingerprints"]):
            raise AnalysisError("WSP time axis mismatch")
        plan["time_axes"] = {"s_"+sha[:20]:clock for sha,clock in clocks.items()}
    matrices = project.get("wspMatrices", {})
    if matrices:
        if not matrices.keys() <= set(project["fingerprints"]):
            raise AnalysisError("WSP sample matrix mismatch")
        plan["per_sample"] = {"s_"+sha[:20]:dict(config,state="uncompensated",source="explicit",
                               **({"residual":base["residual"]} if "residual" in base else {}))
                              for sha,config in matrices.items()}
    overrides = project.get("tubeGates", {})
    if not isinstance(overrides, dict) or not overrides.keys() <= set(project["fingerprints"]):
        raise AnalysisError("项目中的独立门与样本不匹配")
    if overrides:
        plan["sample_gates"] = {"s_"+sha[:20]: [gate_rule(g, scales) for g in strategy["gates"]]
                                for sha, strategy in overrides.items()}
    return plan


def transform_axis(raw, scale, inverse=False):
    if scale.startswith("wsp:"):
        from .wsp_scales import transform
        return transform(raw,scale,inverse)
    if scale in ("logicle", "wide"):
        parameters = dict(LOGICLE, w=SCALES[scale]["w"])
        if inverse:
            return transforms.logicle_inverse(raw, None, **parameters)
        return logicle_column(raw, **parameters)
    if scale == "asinh":
        return np.sinh(raw)*COFACTOR if inverse else np.arcsinh(raw/COFACTOR)
    if scale == "log10":
        return 10.0**raw if inverse else np.log10(raw)
    return raw


def initial_scale(sample, index):
    channel = sample.channels[index]
    if channel.role != "signal":
        return "linear"
    if channel.value_range > LOGICLE["t"] and len(sample.acquired) >= 200:
        # Choose one fixed transform per channel for the entire panel. Estimate on
        # a small stride so opening a tube does not transform every signal column.
        x = sample.acquired[::max(1, len(sample.acquired)//2048), index]
        lo, mid, hi = transform_axis(np.quantile(x, [.01, .5, .99]), "logicle")
        if mid > lo + .65*(hi-lo) and mid > .4:
            return "wide"
    return "logicle"


def panel_limits(sample, name, scale):
    """Stable channel-unit viewport anchored to the reference tube, even on append."""
    channel = sample.channels[sample.detectors.index(name)]
    if channel.role == "time" and scale == "log10":
        duration = channel.value_range * (sample.timestep or 1.)
        return [1., max(10., duration)]
    if channel.role == "time" or scale.startswith("wsp:"):
        return None  # acquisition duration and imported scales have their own domains
    top = channel.value_range
    if channel.amplification[0] > 0:
        decades, base = channel.amplification
        top = base * 10. ** decades if decades < 100 else LOGICLE["t"]
    if channel.gain > 0:
        top /= channel.gain
    if not 1 < top <= 2**32:
        top = LOGICLE["t"]
    if scale == "log10":
        return [1., max(10., top)]
    if scale in ("logicle", "wide"):
        # Anchor the negative region in transform space. A rare negative tail
        # must not move zero, and Wide already reserves more space below zero.
        lower = transform_axis(np.array([0. if scale == "wide" else -.05]), scale, inverse=True)[0]
        return [float(lower), max(top, 1e4)]
    if scale == "asinh":
        return [-min(1000., top * .1), top]
    return [0. if channel.role in ("fsc", "ssc") else -top * .02, top]


_SUPER = str.maketrans("-0123456789", "⁻⁰¹²³⁴⁵⁶⁷⁸⁹")


def decade_label(value):
    if value:
        exponent = round(np.log10(abs(value)))
        if np.isclose(abs(value), 10. ** exponent, rtol=1e-12, atol=0):
            return ("−" if value < 0 else "") + "10" + str(exponent).translate(_SUPER)
    return f"{value:g}" if value else "0"


def axis_info(values, scale, limits=None, *, fit=False):
    """Tick labels and manual ranges are in channel units, gate geometry in transformed units."""
    if limits is None:
        low, high = (float(np.min(values)), float(np.max(values))) if len(values) else (0., 1.)
        if fit and len(values) >= 200:
            tail = .001 if scale == "linear" else .01
            left, right = np.quantile(values, (tail, 1-tail))
            if right > left:
                low, high = float(left), float(right)
        pad = (high-low)*(.075 if fit and len(values) >= 200 else .035) if high > low else max(1., abs(low)*.05)
        low, high = low-pad, high+pad
        raw_limits = transform_axis(np.array([low, high]), scale, inverse=True)
    else:
        raw_limits = np.asarray(limits, dtype=float)
        if (raw_limits.shape != (2,) or not np.isfinite(raw_limits).all() or raw_limits[1] <= raw_limits[0]
                or (scale == "log10" and raw_limits[0] <= 0)):
            raise AnalysisError("坐标范围无效")
        low, high = transform_axis(raw_limits, scale)
    if not np.isfinite([low, high, high-low]).all() or high <= low:
        raise AnalysisError("坐标范围无效")
    minor = []
    if scale == "linear":
        step = (high - low) / 6
        unit = 10.0 ** np.floor(np.log10(step))
        step = min((1, 2, 2.5, 5, 10), key=lambda k: abs(k * unit - step)) * unit
        raw = np.arange(np.ceil(low / step), np.floor(high / step) + 1) * step
        pos = raw
    else:
        positive = 10.0 ** np.arange(-12, 39)
        if scale == "log10":
            raw = positive if high-low > 3 else np.sort(np.concatenate([positive,2*positive,5*positive]))
        else:
            raw = np.concatenate((-positive[::-1], [0], positive))
        pos = transform_axis(raw, scale)
        multiples = (positive[:, None] * np.arange(2, 10)).ravel()
        if scale != "log10":
            multiples = np.concatenate((-multiples[::-1], multiples))
        # Thin the crowded linear region near zero, particularly in Logicle.
        for u in (transform_axis(multiples, scale) - low) / (high - low):
            if 0 < u < 1 and (not minor or u - minor[-1] >= .006):
                minor.append(float(u))
        if np.count_nonzero((pos >= low) & (pos <= high)) < 2:
            pos = np.linspace(low,high,6)
            raw = transform_axis(pos, scale, inverse=True)
    ticks = []
    for i in sorted(range(len(raw)), key=lambda j: abs(raw[j])):
        u = (pos[i] - low) / (high - low)
        if 0 <= u <= 1 and all(abs(t["position"]-u) > .085 for t in ticks):
            n = float(raw[i])
            label = f"{n/1e6:g}M" if abs(n) >= 1e6 else f"{n/1e3:g}k" if abs(n) >= 1e3 else f"{n:g}"
            ticks.append(dict(position=float(u), label=label if scale == "linear" else decade_label(n)))
    minor = [u for u in minor if all(abs(u-t["position"]) > .006 for t in ticks)]
    return dict(low=float(low), high=float(high), minimum=float(raw_limits[0]), maximum=float(raw_limits[1]),
                ticks=ticks, minorTicks=minor)


def plot_axis(col, valid, scale, *, root=None, limits=None, gate_fit=False):
    """Fit a display range without changing the event mask or the slider extent."""
    all_values = col if valid is None else col[valid]
    values = all_values
    if root is not None and not root.all():
        values = col[root if valid is None else (root & valid)]
    if gate_fit:
        # Use actual order statistics in display space. Interpolating between
        # an extreme and its neighbour can still flatten a small population.
        trim = len(values) // 100
        if trim:
            last = len(values) - 1 - trim
            values = np.partition(values, (trim, last))[[trim, last]]
    info = axis_info(values, scale, limits, fit=root is not None and not gate_fit)
    # Keep the slider over the entire tube, including any manual extent.
    lower, upper = info["low"], info["high"]
    if len(all_values):
        lower = min(lower, float(all_values.min()))
        upper = max(upper, float(all_values.max()))
    rail = transform_axis(np.linspace(lower, upper, 129), scale, inverse=True)
    if np.isfinite(rail).all():
        info["rail"] = rail.tolist()
    return info


def source_key(path):
    st = path.stat()
    return path, st.st_mtime_ns, st.st_ctime_ns, st.st_size, st.st_ino, st.st_dev


def read_keys(keys, previous, reader, *, progress=None):
    """Ordered, bounded prefetch. Only publish after the caller validates the panel."""
    missing = list(dict.fromkeys(k for k in keys if k not in previous))
    samples = previous.copy()
    if not missing:
        return samples
    if progress:
        progress("read", 0, len(missing))
    def read(key):
        try:
            return reader(key[0])
        except (ValueError, KeyError, TypeError, OSError) as exc:
            return AnalysisError(str(exc))
    def collect(results):
        for i, (key, result) in enumerate(zip(missing, results), 1):
            samples[key] = result
            if progress:
                progress("read", i, len(missing))

    # Limit concurrent snapshots, especially for integer or high-channel tubes.
    if len(missing) > 1 and max(k[3] for k in missing) < ram() // 16:
        with ThreadPoolExecutor(max_workers=2, thread_name_prefix="fcs") as pool:
            collect(pool.map(read, missing))
    else:
        collect(map(read, missing))
    return samples


def _preparation_key(plan, sample):
    return _config_key([plan.get("per_sample", {}).get(sample.id, plan["compensation"]),
                        plan["transforms"], plan.get("time_axes", {}).get(sample.id)])


def _gate_path(gates, parent):
    """Keep the requested population and its ancestors in source order."""
    if parent == "All":
        return []
    path = []
    for gate in reversed(gates):
        if gate["id"] == parent:
            path.append(gate)
            parent = gate.get("parent", "All")
            if parent == "All":
                return path[::-1]
    raise AnalysisError("样本或父门无效")


@dataclass(frozen=True)
class AnalysisView:
    directory: Path
    panel: object
    prepared: tuple
    columns: ColumnCache
    masks: tuple
    slots: dict
    cluster_cache: dict


@dataclass
class Session:
    directory: Path
    key: tuple | None = None
    panel: object = None
    prepared: tuple = ()
    base: tuple = ()
    rules: tuple = ()
    exclusions: tuple = ()
    masks: tuple = ()
    summaries: tuple = ()
    stat_cache: tuple = ()
    extrema: tuple = ()
    columns: object = None
    initial_axis: object = None
    views: OrderedDict = field(default_factory=OrderedDict)
    rule_keys: tuple = ()
    training_scope: tuple | None = None
    umap_cache: dict = field(default_factory=dict)
    cluster_cache: dict = field(default_factory=dict)
    gate_store: Path | None = None

    def cache_columns(self):
        # Bounded per-session cache. Skip transforms on unused channels, especially
        # on first load of an unmixed panel with many fluorescence parameters.
        session = weakref.proxy(self)
        self.views.clear()
        self.umap_cache.clear()
        self.cluster_cache.clear()

        def lookup(index, name, scale):
            return gate_column(session.prepared[index], name, scale_rule(scale))

        lookup = ColumnCache(lookup)

        # Gate edits leave the initial viewport intact. Cleaning changes All,
        # so include its settings in the key without retaining old event masks.
        @lru_cache(maxsize=128)
        def initial_axis(index, name, scale, _exclusions):
            col, valid = lookup(index, name, scale)
            limits = panel_limits(session.panel.samples[0], name, scale)
            return plot_axis(col, valid, scale, limits=limits,
                             root=session.masks[index]["All"] if limits is None else None)

        self.columns = lookup
        self.initial_axis = initial_axis

    def compute(self, index, gates, exclusion=None, *, packed=False, previous=None, snapshot=None, axis_pool=None):
        def scale_name(rule):
            if rule is None:
                return "linear"
            if rule.get("kind") == "wsp":
                return rule["key"]
            return next(key for key, value in SCALES.items() if value == rule)

        def get(name, rule):
            return self.columns(index, name, scale_name(rule))

        def subset(name, rule, rows):
            return self.columns.subset(index, name, scale_name(rule), rows)
        return populations(self.prepared[index], gates, column=get, subset=subset, exclusion=exclusion,
                           packed=packed, previous=previous, snapshot=snapshot, axis_pool=axis_pool)


    def loaded_samples(self):
        return dict(zip(self.key, self.panel.samples)) if self.key else {}

    def column_store(self, keys):
        if (self.gate_store is not None and ram() <= 8 << 30
                and sum(key[3] for key in keys) >= SHARED_PANEL_BYTES):
            return self.gate_store
        return None

    def _loaded_slots(self, subset):
        """Resolve original tubes without shrinking or renumbering a warm panel."""
        if not self.masks or len(self.masks) != len(self.panel.samples):
            return None
        by_source = {key: i for i, key in enumerate(self.key)}
        try:
            slots = [by_source[source_key(Path(p))] for p in subset["paths"]]
        except (KeyError, OSError):
            return None
        if len(set(slots)) != len(slots):
            return None
        plan = self._validated_plan(subset)
        for slot, sha in zip(slots, subset["fingerprints"]):
            sample = self.panel.samples[slot]
            if sample.fingerprint != sha:
                raise AnalysisError("原始文件指纹已变化，已阻止复用旧门")
            if self.base[slot] != _preparation_key(plan, sample):
                return None
        return slots, plan

    def _refresh_paths(self, slots, plan, parent, progress):
        # Deferred tubes may still use older rules than the active tube.
        # Compare only the requested ancestry, including its axis transforms.
        rules, filters, keys = list(self.rules), list(self.exclusions), list(self.rule_keys)
        changed = []
        for i in slots:
            sid = self.panel.samples[i].id
            path = plan.get("sample_gates", {}).get(sid, plan["gates"])
            exclusion = plan.get("exclusions", {}).get(sid)
            key = _config_key(path), _config_key(exclusion)
            if (parent in self.masks[i] and self.rule_keys[i][1] == key[1]
                    and _config_key(_gate_path(self.rules[i], parent)) == key[0]):
                continue
            rules[i], filters[i], keys[i] = path, exclusion, key
            changed.append(i)
        if changed:
            self._gate_batch(changed, tuple(rules), tuple(filters), tuple(keys), progress, publish=False)

    def analysis_view(self, project, indices, parent, progress=None, *, linking=False):
        paths, hashes = project["paths"], project["fingerprints"]
        if (not indices or any(type(i) is not int or not 0 <= i < len(paths) for i in indices)
                or list(indices) != sorted(set(indices)) or len(hashes) != len(paths)):
            raise AnalysisError("样本或父门无效")
        selected = [hashes[i] for i in indices]
        subset = dict(project, selected=0, focus=parent, paths=[paths[i] for i in indices],
                      fingerprints=selected)
        for key in ("wspTime", "wspMatrices", "exclusions", "tubeGates"):
            if key in project:
                subset[key] = {sha:project[key][sha] for sha in selected if sha in project[key]}
        overrides = subset.get("tubeGates", {})
        subset["gates"] = (_gate_path(project["gates"], parent)
                           if any(sha not in overrides for sha in selected) else [])
        for sha, strategy in overrides.items():
            overrides[sha] = dict(strategy, gates=_gate_path(strategy["gates"], parent))
        # A link after deletion of the entire strategy should drop its old path.
        cleared = linking and not project["gates"] and not project.get("tubeGates")
        cached = None if cleared else self._loaded_slots(subset)
        if cached is None:
            self.evaluate(subset, progress=progress, publish=False)
            loaded = range(len(indices))
        else:
            loaded, plan = cached
            self._refresh_paths(loaded, plan, parent, progress)
        if any(parent not in self.masks[i] for i in loaded):
            raise AnalysisError("样本或父门无效")
        # Only the first link following a fit shares that fit's parent. Later
        # highlights must remain readable even if the old gate was deleted.
        self.training_scope = (tuple(indices), "All" if linking else parent, tuple(hashes))
        # Never renumber output keys or cluster rows, even for non-contiguous selections.
        masks = [None] * len(paths)
        slots = dict(zip(indices, loaded))
        for i, slot in slots.items():
            masks[i] = self.masks[slot]
        return AnalysisView(self.directory, self.panel, self.prepared, self.columns, tuple(masks), slots,
                            self.cluster_cache)

    def _validated_plan(self, project):
        if project.get("schema") not in (2, 3):
            raise AnalysisError("不支持此项目版本")
        if project["x"] == project["y"] or any(project[k] not in self.panel.detectors for k in ("x", "y")):
            raise AnalysisError("请指定面板中的两个不同通道")
        return plan_for(project, self.panel.detectors)

    def evaluate(self, project, *, loaded=None, progress=None, deferred=None, worker_limit=6, publish=True):
        self.training_scope = None
        if project.get("schema") not in (2, 3):
            raise AnalysisError("不支持此项目版本")
        paths = [Path(p) for p in project["paths"]]
        if not paths or not all(p.is_file() and p.suffix.lower() == ".fcs" for p in paths):
            raise AnalysisError("找不到原始 FCS，请恢复到保存项目时的位置后重试")
        selected = project["selected"]
        if not 0 <= selected < len(paths):
            raise AnalysisError("找不到项目选中的样本")
        key = tuple(map(source_key, paths))
        if loaded is not None and tuple(loaded) != key:
            raise AnalysisError("导入期间原始 FCS 已改变，请重新导入")
        if key != self.key:
            # Keep already verified files in memory when appending a batch. Never
            # reuse prepared columns across a reorder or a changed file.
            previous = self.loaded_samples() if loaded is None else loaded
            fingerprints = dict(zip(paths, project["fingerprints"]))
            store = self.column_store(key)

            def read(path):
                axes = (project["x"] or "FSC-A", project["y"] or "SSC-A") if path == paths[selected] else ()
                if store is None:
                    return read_sample(path, preload=axes) if axes else read_sample(path)
                return read_sample(path, preload=axes, workspace=store, expected=fingerprints.get(path))

            verified = read_keys(key, previous, read, progress=progress)
            for k in key:
                if isinstance(verified[k], AnalysisError):
                    raise verified[k]
            if tuple(map(source_key, paths)) != key:
                raise AnalysisError("导入期间原始 FCS 已改变，请重新导入")
            panel = align(verified[k] for k in key)
            del previous, verified
            if not self.key or key[:len(self.key)] != self.key:
                self.prepared, self.masks, self.columns = (), (), None
            self.panel, self.key = panel, key
        samples = self.panel.samples
        known = project["fingerprints"]
        if len(known) > len(samples) or any(k != s.fingerprint for k, s in zip(known, samples)):
            raise AnalysisError("原始文件指纹已变化，已阻止复用旧门")
        if not project["x"] and not project["y"] and not known and not project["gates"]:
            names = self.panel.detectors
            project["x"] = "FSC-A" if "FSC-A" in names else names[0]
            available = [name for name in names if name != project["x"]]
            if not available:
                raise AnalysisError("至少需要两个通道")
            project["y"] = "SSC-A" if "SSC-A" in available else available[0]
            for j, channel in enumerate(samples[0].channels):
                project["scales"].setdefault(channel.detector, initial_scale(samples[0], j))
        plan = self._validated_plan(project)
        base = tuple(_preparation_key(plan, s) for s in samples)
        if not self.prepared or self.base != base or len(self.prepared) != len(samples):
            changing = not self.prepared or self.base != base[:len(self.prepared)]
            kept = () if changing else self.prepared
            total = len(samples) - len(kept)
            if progress:
                progress("prepare", 0, total)
            def prepare_sample(i, s):
                result = prepare(s, plan.get("per_sample",{}).get(s.id,plan["compensation"]), plan["transforms"],
                                 time_axis=plan.get("time_axes",{}).get(s.id))
                if progress:
                    progress("prepare", i + 1 - len(kept), total)
                return result
            self.prepared = kept + tuple(prepare_sample(i, samples[i]) for i in range(len(kept), len(samples)))
            self.base = base
            if changing:
                self.masks = ()
                self.cache_columns()
        rules = tuple(plan.get("sample_gates", {}).get(s.id, plan["gates"]) for s in samples)
        # Editing an isolated tube should not invalidate every other population.
        filters = tuple(plan.get("exclusions", {}).get(s.id) for s in samples)
        self.columns.active = selected
        shared = _config_key(plan["gates"])
        keys = tuple((shared if rule is plan["gates"] else _config_key(rule), _config_key(filters[i]))
                     for i, rule in enumerate(rules))
        # A warm interactive render needs only the selected tube. Keep each
        # deferred mask paired with its actual rules and cache key, so switching
        # tubes or requesting a full report will still evaluate every change.
        # A different panel, compensation or root filter requires a full pass.
        if (deferred is not None and len(self.masks) == len(samples)
                and all(old[1] == new[1] for old, new in zip(self.rule_keys, keys))):
            deferred.update(i for i in range(len(samples)) if i != selected and self.rule_keys[i] != keys[i])
            if deferred:
                rules = tuple(self.rules[i] if i in deferred else rule for i, rule in enumerate(rules))
                keys = tuple(self.rule_keys[i] if i in deferred else key for i, key in enumerate(keys))
        order = [selected] + [i for i in range(len(samples)) if i != selected]
        pending = [i for i in order if i >= len(self.masks) or self.rule_keys[i] != keys[i]]
        if pending:
            self._gate_batch(pending, rules, filters, keys, progress, worker_limit, publish)
        if project["focus"] not in self.masks[project["selected"]]:
            raise AnalysisError("项目选中的门不存在")
        return plan

    def _gate_batch(self, pending, rules, filters, keys, progress, worker_limit=6, publish=True):
        results = list(self.masks) + [None] * (len(self.panel.samples)-len(self.masks))

        def compute_tube(i):
            old = self.masks[i] if i < len(self.masks) and self.rule_keys[i][1] == keys[i][1] else None
            snapshot = None
            if self.gate_store is not None and (rules[i] or filters[i]):
                snapshot = GateSnapshot(self.gate_store, self.prepared[i], filters[i], rules[i])
            result = self.compute(i, rules[i], filters[i], packed=True, previous=old, snapshot=snapshot,
                                  axis_pool=axis_pool)
            if not publish and old is not None and rules[i]:
                # Keep at most one full index across path-only revisions. A
                # later render can still reuse siblings with matching lineage.
                result.full_rules = old.full_rules if old.full_rules is not None else old.by_rule
            if snapshot is not None and publish:
                snapshot.publish(result)
            return result

        # Reserve a free thread before allowing a tube to wait on a second
        # axis in the same pool. Keep result publication in request order.
        if progress:
            progress("gates", 0, len(pending))
        largest = max(len(self.prepared[i].values) for i in pending)
        workers = min(2 * len(pending), worker_budget(largest, worker_limit))
        parallel = workers > 1 and largest >= 20000
        with (ThreadPoolExecutor(workers, thread_name_prefix="tube") if parallel else nullcontext()) as pool:
            axis_pool = pool if workers > len(pending) else None
            compute = pool.map if pool and len(pending) > 1 else map
            for done, (i, result) in enumerate(zip(pending, compute(compute_tube, pending)), 1):
                results[i] = result
                if progress:
                    progress("gates", done, len(pending))
        masks = tuple(results)
        self.summaries = tuple(self.summaries[i] if i < len(self.masks) and self.masks[i] is mask
                               else list(statistics(mask, rules[i])) for i, mask in enumerate(masks))
        self.stat_cache = tuple(self.stat_cache[i] if i < len(self.masks) else OrderedDict()
                                for i in range(len(masks)))
        self.extrema = tuple(self.extrema[i] if i < len(self.masks) and self.rule_keys[i][1] == keys[i][1]
                             else {} for i in range(len(masks)))
        self.exclusions = deepcopy(filters)
        self.masks, self.rules, self.rule_keys = masks, deepcopy(rules), keys

    def summary(self, i):
        s = self.panel.samples[i]
        return dict(file=s.name, sha=s.fingerprint, version=s.version,
                    stats=self.summaries[i], acquired=len(s.raw))

    def matrix_preview(self, project, residual):
        """Freeze row membership at the committed gate while editing a copy."""
        plan = self.evaluate(project)
        i = project["selected"]
        sample = self.panel.samples[i]
        indices = np.flatnonzero(self.masks[i][project["focus"]])
        total = len(indices)
        if total > 4096:
            indices = np.random.default_rng(42).choice(indices, 4096, replace=False)
        base, _ = _compensate(sample, plan.get("per_sample",{}).get(sample.id,plan["compensation"]), indices)
        corrected = adjust(sample, base, residual)
        names = residual["detectors"]
        # Fixed axes for the entire gesture, even if the edited events leave the view.
        axes = []
        points = np.empty((2, len(names), len(indices)), dtype="<f4")
        for j, name in enumerate(names):
            col = sample.detectors.index(name)
            x = transform_axis(base[:, col], "asinh")
            y = transform_axis(corrected[:, col], "asinh")
            lo, hi = np.quantile(x, [.005,.995]) if total else (-1.,1.)
            pad = max(.5, (hi-lo)*.15)
            bounds = transform_axis(np.array([min(lo,0)-pad,max(hi,0)+pad]),"asinh",inverse=True)
            axis = axis_info(x,"asinh",bounds)
            axes.append(axis)
            for k, values in enumerate((x,y)):
                points[k,j] = (values-axis["low"])/(axis["high"]-axis["low"])
        points.tofile(self.directory / "matrix.f32")
        return dict(axes=axes,count=len(indices),total=total)

    def execute(self, command, project, draft=None, *, point_tokens=None, selected_only=False, progress=None):
        deferred = set() if selected_only and command in ("render", "preview") else None
        plan = self.evaluate(project, deferred=deferred, progress=progress)

        def summaries():
            rows = [self.summary(i) for i in range(len(self.prepared))]
            for i in deferred or ():
                rows[i].update(stats=rows[i]["stats"][:1], pending=True)
            return rows

        if command == "summaries":
            return dict(samples=summaries())
        selected = project["selected"]
        focused = project["focus"]
        if command == "appendBatch":
            return dict(samples=[self.summary(i) for i in range(len(project["fingerprints"]), len(self.prepared))])
        if command == "append":
            return self.summary(len(self.prepared)-1)
        if command == "export":
            # No UI-supplied destination in this process. The app publishes complete exports only.
            target = self.directory / "export"
            run(project["paths"], output=target, plan=plan)
            report = json.loads((target / "manifest.json").read_text())
            for m, s, masks, rules in zip(report["samples"], self.panel.samples, self.masks, self.rules):
                if s.fingerprint != m["sha256"] or m["statistics"] != list(statistics(masks, rules)):
                    raise AnalysisError("源数据已改变，取消导出")
            (target / "plan.json").write_text(json.dumps(plan, ensure_ascii=False, indent=2))
            return {}
        if command == "preview":
            if not draft or draft.get("parent") != focused:
                raise AnalysisError("已切换父门，请重新绘制")
            # The same inclusion rules are used for previews, save and CLI export.
            regions = ["Q1", "Q2", "Q3", "Q4"] if draft["kind"] == "quadrant" else ["selection"]
            counts = []
            for region in regions:
                rule = dict(draft, id="Preview", parent="All")
                if region != "selection":
                    rule["region"] = region
                preview = self.compute(selected, [gate_rule(rule, project["scales"])])["Preview"]
                counts.append(int((preview & self.masks[selected][focused]).sum()))
            return dict(counts=counts)
        if command != "render":
            raise AnalysisError("未知请求")
        # A gate edit below the displayed parent often changes only counts.
        # Reuse pixels only if the exact membership, axes and viewport match
        # and Swift still owns the original, immutable mapping.
        view = (self.masks[selected].records[focused].token,
                _config_key([project[k] for k in ("x","y","scales")]),
                _config_key([project.get(k) for k in ("ranges","fitGate","fullRange")]))
        if point_tokens is not None and view in self.views:
            prior = self.views[view]
            if prior["pointToken"] in point_tokens:
                self.views.move_to_end(view)
                return dict(prior, samples=summaries())
        mask = self.masks[selected][focused]
        axes = []
        count = int(mask.sum())
        points = np.empty((count, 2), dtype="<f4")
        outside = np.zeros(count, dtype=bool)
        ranges = project.get("ranges", {})
        gate_fit = project.get("fitGate") is True
        fit = gate_fit or not project.get("fullRange", False)
        exclusions = _config_key(self.exclusions[selected])
        for i, name in enumerate((project["x"], project["y"])):
            scale = project["scales"].get(name, "linear")
            col, valid = self.columns(selected, name, scale)
            if gate_fit and (mask if valid is None else mask & valid).any():
                info = plot_axis(col, valid, scale, root=mask, gate_fit=True)
            elif fit and (gate_fit or ranges.get(name) is None):
                info = self.initial_axis(selected, name, scale, exclusions)
            else:
                info = plot_axis(col, valid, scale, limits=ranges.get(name))
            axes.append(info)
            # Clip only detached display blocks, keeping the scratch space
            # independent of the number of events in a full-tube scatter.
            low, high = info["low"], info["high"]
            values = col if count == len(col) else col[mask]
            if valid is not None:
                valid = valid if count == len(col) else valid[mask]
            if i == 0:
                bins = np.zeros(HISTOGRAM_BINS, dtype=np.int64)
            for first in range(0, count, 131072):
                rows = slice(first, first + 131072)
                block = values[rows]
                outside[rows] |= (block < low) | (block > high)
                shown = np.clip(block, low, high)
                if valid is not None:
                    invalid = ~valid[rows]
                    outside[rows] |= invalid
                    shown[invalid] = low
                if i == 0:
                    bins += np.histogram(shown, bins=HISTOGRAM_BINS, range=(low, high))[0]
                shown -= low
                shown /= high - low
                points[rows, i] = shown
            if i == 0:
                histogram = bins.tolist()
                histogram_piled = int(outside.sum())
        points.tofile(self.directory / "points.f32")
        result = dict(axes=axes, histogram=histogram, count=count, pointCount=len(points),
                    piled=int(outside.sum()), histogramPiled=histogram_piled,
                    x=project["x"], y=project["y"], scales=project["scales"],
                    samples=summaries(),
                    channels=[dict(name=c.detector, marker=c.marker, role=c.role,
                                   unit=("s" if self.panel.samples[selected].timestep or self.prepared[selected].time_axis else c.unit or "ticks") if c.role == "time" else c.unit)
                              for c in self.panel.samples[0].channels])

        if point_tokens is not None:
            result["pointToken"] = str(uuid4())
            self.views[view] = {k:v for k,v in result.items() if k != "samples"}
            self.views.move_to_end(view)
            while len(self.views) > 6:
                self.views.popitem(last=False)
        return result

    def dispatch(self, message, *, progress=None):
        if message["protocol"] != PROTOCOL:
            raise AnalysisError("请更新应用和分析内核")
        project = message["project"]
        if message["command"] == "wsp":
            from .wsp import import_workspace
            return import_workspace(self, Path(message["workspacePath"]), message.get("sampleFolder"), progress=progress)
        if message["command"] == "excel":
            from .workbooks import export
            return export(self.directory, message["sheets"], message["separate"])
        if message["command"] == "acquisition":
            from .cleaning import profile
            self.evaluate(project)
            return profile(self,project,message["color"])
        if message["command"] == "matrix":
            return self.matrix_preview(project, message["adjustment"])
        if message["command"] in ("markerMedians", "markerHeatmap"):
            from .clustering import saved_medians
            opts = message["analysis"]
            # Saved labels already carry sample and event IDs, even for deleted gates.
            view = self.analysis_view(project, opts["indices"], "All", progress)
            return saved_medians(view, opts, include_heat=message["command"] == "markerHeatmap")
        if message["command"] == "report":
            from .explore import analyze
            opts = message["analysis"]
            if opts["kind"] == "clusters":
                view = self.analysis_view(project, opts["indices"], opts["parent"], progress)
            else:
                self.evaluate(project)
                view = self
            if "prototype" in message:
                opts["prototype"] = message["prototype"]
            return analyze(view, opts, project["scales"], progress=progress)
        if message["command"] in ("umap", "link"):
            from . import reduction
            if message["command"] == "umap":
                opts = message["options"]
                view = self.analysis_view(project, opts["indices"], opts["parent"], progress)
                return reduction.fit(view, opts, progress=progress, cache=self.umap_cache)
            return reduction.link(self, project, message)
        return self.execute(message["command"], project, message.get("draft"),
                            point_tokens=message.get("pointTokens"), selected_only=message.get("selectedOnly") is True,
                            progress=progress)


def progress_reporter(serial, stream=None):
    # MLX diagnostics are redirected during fitting. Keep the original protocol pipe.
    if stream is None:
        stream = sys.stdout
    last = 0.
    previous = None

    def report(stage, current=None, total=None, *, run=None, runs=None):
        nonlocal last, previous
        now = monotonic()
        key = (stage, run)
        if key == previous and current != total and now - last < .1:
            return
        last, previous = now, key
        update = dict(stage=stage)
        if total is not None:
            update.update(current=current, total=total)
        if run is not None:
            update.update(run=run, runs=runs)
        print(json.dumps(dict(protocol=PROTOCOL, serial=serial, progress=update)), file=stream, flush=True)
    return report


def main():
    # Native libraries can bypass redirect_stdout and write to descriptor 1.
    # Reserve a separate descriptor for the JSON protocol, including progress.
    protocol = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8")
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    session = Session(Path(sys.argv[1]), gate_store=Path(sys.argv[2]) if len(sys.argv) > 2 else None)
    for line in sys.stdin.buffer:
        req = {}
        try:
            req = json.loads(line, object_pairs_hook=_unique_keys)
            # Older callers expect exactly one response line per request.
            requested = ((req.get("wspProgress") is True and req.get("command") == "wsp") or
                         (req.get("analysisProgress") is True and req.get("command") in ("umap", "report", "summaries")))
            progress = progress_reporter(req["serial"], protocol) if requested else None
            result = session.dispatch(req, progress=progress)
            response = dict(protocol=PROTOCOL, serial=req["serial"], **result)
            text = json.dumps(response, ensure_ascii=False, allow_nan=False)
        except Exception as exc:
            text = json.dumps(dict(protocol=PROTOCOL, serial=req.get("serial", -1),
                                   error=str(exc).strip() or type(exc).__name__))
        print(text, file=protocol, flush=True)


if __name__ == "__main__":
    main()

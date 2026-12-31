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

from .cache import ColumnCache, GateSnapshot, config_key as _config_key, ram, rendering, worker_budget
from .analysis import prepare, _compensate, adjust, automatic_mode, logicle_column
from .fcs import AnalysisError, ColumnMatrix, PanelPreload, align, channel_bounds, read_sample
from .display_columns import DisplayColumns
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
    "scatterAsinh": dict(kind="asinh", cofactor=2.**18),
}


def scale_rule(scale):
    if scale in SCALES:
        return SCALES[scale]
    if isinstance(scale,str) and scale.startswith("wsp:"):
        from .wsp_scales import parameters
        parameters(scale)
        return dict(kind="wsp",key=scale)
    raise AnalysisError(f"未知坐标变换 {scale}")


def scale_name(rule):
    if rule is None:
        return "linear"
    if rule.get("kind") == "wsp":
        return rule["key"]
    return next(key for key, value in SCALES.items() if value == rule)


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


def plan_for(project, panel):
    detectors = panel.detectors
    if project["mode"] != "auto" and project["mode"] not in COMPENSATION:
        raise AnalysisError("请选择数据的补偿状态")
    scales = project["scales"]
    if not isinstance(scales, dict) or not scales.keys() <= set(detectors):
        raise AnalysisError("项目中的通道设置与 FCS 不一致")
    for scale in scales.values():
        scale_rule(scale)
    # Each gate carries the transforms used when drawn. Display changes must never
    # recalculate an existing gate under a different coordinate system.
    # Resolve auto to ordinary CLI configurations, including the first render
    # and appends where the client doesn't yet know the new fingerprints.
    base = COMPENSATION.get(project["mode"], {"state": "unknown"}).copy()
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
    modes = project.get("tubeModes", {})
    if (not isinstance(modes, dict) or not modes.keys() <= set(project["fingerprints"])
            or any(m not in ("auto", "raw") for m in modes.values())):
        raise AnalysisError("样本补偿设置无效")
    if project["mode"] == "auto" or modes:
        configs = {}
        for sample in panel.samples:
            mode = modes.get(sample.fingerprint, project["mode"])
            if sample.fingerprint in matrices:
                continue
            if mode == "auto":
                decision = automatic_mode(sample)
                mode = ("embedded" if decision == "embedded" else
                        "unmixed" if decision in ("processed", "disabled", "spectral") else "raw")
            config = COMPENSATION[mode].copy()
            if "residual" in base:
                config["residual"] = base["residual"]
            configs[sample.id] = config
        plan["per_sample"] = configs
    if matrices:
        if not matrices.keys() <= set(project["fingerprints"]):
            raise AnalysisError("WSP sample matrix mismatch")
        plan.setdefault("per_sample", {}).update({"s_"+sha[:20]:dict(config,state="uncompensated",source="explicit",
                               **({"residual":base["residual"]} if "residual" in base else {}))
                              for sha,config in matrices.items()})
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
    if scale in ("asinh", "scatterAsinh"):
        cofactor = SCALES[scale]["cofactor"]
        return np.sinh(raw)*cofactor if inverse else np.arcsinh(raw/cofactor)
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


# Only the viewport estimator samples. Histogram, XY and all masks use every row.
AXIS_PROBE = 8192
AXIS_PROBE_BYTES = 64 << 20


def _viewport_budget(panel_bytes, memory):
    # A new axis otherwise faults scattered rows from every large snapshot.
    # Borrow only for the existing deterministic samples during the DATA scan.
    if panel_bytes < 2 << 30 or memory <= 8 << 30:
        return AXIS_PROBE_BYTES
    return max(AXIS_PROBE_BYTES, min(384 << 20, memory // 40))


def _viewport_bytes(samples):
    total = 0
    for sample in samples:
        probe = getattr(sample.acquired, "probe", None)
        if probe is not None:
            total += probe.nbytes
        total += sum(a.nbytes for a in getattr(sample.acquired, "axis_samples", {}).values())
    return total


@lru_cache(maxsize=32)
def _probe_rows(n):
    if n <= AXIS_PROBE:
        return slice(0, n)
    # One row per acquisition interval. Jitter avoids aliasing periodic events.
    rows = ((np.arange(AXIS_PROBE) + np.random.default_rng(347).random(AXIS_PROBE))
            * (n / AXIS_PROBE)).astype(np.intp)
    rows[0], rows[-1] = 0, n - 1
    return rows


def _scatter_limits(ordered, lo, hi, width, support):
    """Ignore a detached singleton or pair, never a probe-thinned population."""
    # The probe always includes the first and last events. Even two acquisition
    # spikes can therefore be overrepresented. Only consult the full root when
    # an empty gap exceeds the width of the central 90% of this tube.
    for count in (2, 1):
        j = lo + count
        if ordered[j] - ordered[j-1] > width and not support(
                (float(ordered[j]) + float(ordered[j-1])) / 2, True):
            lo = j
            break
    for count in (2, 1):
        j = hi - count
        if ordered[j] - ordered[j-1] > width and not support(
                (float(ordered[j]) + float(ordered[j-1])) / 2, False):
            hi = j
            break
    return lo, hi


def _tube_limits(values, scale, edges=None, *, scatter_support=None):
    """Estimate in display units, without assuming $PnR bounds corrected events."""
    if not len(values):
        return None
    ordered = np.sort(values)
    n = len(ordered)
    trim = max(1, n // 20) if n >= 8 else 0
    left, right = float(ordered[trim]), float(ordered[-1-trim])
    # Recover tails (including small separated populations) within a few body
    # widths. A lone saturation spike must not set the entire linear viewport.
    # Allow a wider search in compressed fluorescence scales around zero.
    floor = {"logicle": .23, "wide": .23, "asinh": 2.4, "log10": 1.5}.get(scale, 0.)
    if n >= 100:
        # A burst of saturation can reach the 5th or 95th percentile. Only
        # rein it in when it is far beyond the central 80% of the sample.
        a, b = float(ordered[n//10]), float(ordered[-1-n//10])
        inner = max(b-a, floor)
        if inner > 0:
            left, right = max(left, a-4*inner), min(right, b+4*inner)
    span = max(right-left, floor)
    if span == 0:
        # Quantized/zero-heavy channels can have a real second population
        # despite a zero central span. Ignore isolated extremes on either side.
        span = max(abs(left)*.1, 1.)
        if n >= 4:
            span = max(span, left-float(ordered[1]), float(ordered[-2])-right)
    lo = ordered.searchsorted(left - 4*span)
    hi = ordered.searchsorted(right + 4*span, side="right")
    if scatter_support is not None and n >= 100 and right > left:
        lo, hi = _scatter_limits(ordered, lo, hi, right-left, scatter_support)
    elif n >= 20 and right > left:
        # Do not let a single isolated event exploit the nonlinear search floor.
        if ordered[lo+1]-ordered[lo] > 2*(right-left):
            lo += 1
        if ordered[hi-1]-ordered[hi-2] > 2*(right-left):
            hi -= 1
    low, high = float(ordered[lo]), float(ordered[hi-1])
    # Keep real tails just outside the probe without opening the viewport
    # to a distant single spike. Edge measurements use the same scale.
    if edges is not None and high > low:
        allowance = .2 * (high-low)
        if low-allowance <= edges[0] < low:
            low = float(edges[0])
        if high < edges[1] <= high+allowance:
            high = float(edges[1])
    if low == high:
        pad = max(span*.2, abs(low)*.025)
    else:
        pad = (high-low)*.02
    # An excluded spike obscures the true end of that tail. Leave a little
    # extra room on that side only for ordinary events missed by the probe.
    low -= pad * (3 if edges is not None and edges[0] < low else 1)
    high += pad * (3 if edges is not None and edges[1] > high else 1)
    # Include zero if nearby. A narrow positive population far from zero
    # should still occupy a useful fraction of the plot.
    if scale != "log10":
        zero = {"logicle": LOGICLE["w"]/LOGICLE["m"], "wide": SCALES["wide"]["w"]/LOGICLE["m"]}.get(scale, 0.)
        if low > zero and low-zero < .04*(high-low):
            low = zero - pad
        elif high < zero and zero-high < .04*(high-low):
            high = zero + pad
    # Round outwards to stabilize equivalent tubes as a batch arrives.
    # Tick placement is independent. Coarse decade rounding here previously
    # added another 5–15% of empty space around a tightly fitted population.
    step = 10. ** (np.floor(np.log10(high-low))-2)
    return float(np.floor(low/step)*step), float(np.ceil(high/step)*step)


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
        if scale == "scatterAsinh":
            positive = np.sort(np.concatenate([positive, 2*positive, 5*positive]))
        if scale == "log10":
            raw = positive if high-low > 3 else np.sort(np.concatenate([positive,2*positive,5*positive]))
        else:
            raw = np.concatenate((-positive[::-1], [0], positive))
        pos = transform_axis(raw, scale)
        multiples = (10.0 ** np.arange(-12, 39)[:, None] * np.arange(2, 10)).ravel()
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
            n = float(raw[i]) or 0.0  # A negative lower bound can make ceil return -0.
            label = f"{n/1e6:g}M" if abs(n) >= 1e6 else f"{n/1e3:g}k" if abs(n) >= 1e3 else f"{n:g}"
            ticks.append(dict(position=float(u), label=label if scale in ("linear","scatterAsinh") else decade_label(n)))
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
    # Reserve most slider travel for the visible region even with an extreme
    # outlier. Still make both ends of the entire tube reachable.
    start, end = info["low"], info["high"]
    if upper-lower > 3*(end-start):
        before = 16 if lower < start else 0
        after = 16 if upper > end else 0
        steps = np.concatenate((np.linspace(lower, start, before, endpoint=False),
                                np.linspace(start, end, 129-before-after),
                                np.linspace(end, upper, after+1)[1:]))
    else:
        steps = np.linspace(lower, upper, 129)
    rail = transform_axis(steps, scale, inverse=True)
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
    panel_axes: dict = field(default_factory=dict)
    axis_probes: dict = field(default_factory=dict)
    axis_bounds: dict = field(default_factory=dict)
    views: OrderedDict = field(default_factory=OrderedDict)
    rule_keys: tuple = ()
    training_scope: tuple | None = None
    umap_cache: dict = field(default_factory=dict)
    cluster_cache: dict = field(default_factory=dict)
    gate_store: Path | None = None
    focused_rows: tuple | None = None
    links: dict = field(default_factory=dict)
    background: bool = False
    display_store: DisplayColumns | None = None
    rendered: bool = False

    def large_workspace(self):
        if self.gate_store is not None and self.key and sum(k[3] for k in self.key) >= 2 << 30:
            return self.gate_store
        return None

    def prepare_display(self, project, axes):
        index = project["selected"]
        if (self.background or not self.rendered or index >= len(project["fingerprints"])
                or self.prepared[index].corrected is not self.prepared[index].sample.acquired):
            return
        with self.columns.lock:
            missing = [name for name, scale in axes.items()
                       if (index, name, scale) not in self.columns.entries]
        if missing:
            if self.display_store is None:
                self.display_store = DisplayColumns(self.directory)
            self.display_store.request(self.prepared[index], missing, project["fingerprints"][index])

    def trim_caches(self):
        """Called between requests only. Keep the verified panel and gate state."""
        self.links.clear()
        self.umap_cache.clear()
        self.cluster_cache.clear()
        self.focused_rows = None
        self.views.clear()
        if self.display_store is not None:
            self.display_store.trim()
        if self.columns is not None:
            self.columns.trim_inactive()
        for item in self.prepared:
            for matrix in (item.sample.raw, item.sample.acquired, item.corrected):
                if hasattr(matrix, "trim_decoded"):
                    matrix.trim_decoded()

    def cache_columns(self):
        # Bounded per-session cache. Skip transforms on unused channels, especially
        # on first load of an unmixed panel with many fluorescence parameters.
        session = weakref.proxy(self)
        self.rendered = False
        self.display_store = None
        self.views.clear()
        self.focused_rows = None
        self.panel_axes.clear()
        self.axis_probes.clear()
        self.axis_bounds.clear()
        self.umap_cache.clear()
        self.cluster_cache.clear()

        def lookup(index, name, scale):
            return gate_column(session.prepared[index], name, scale_rule(scale))

        lookup = ColumnCache(lookup)

        # Gate edits leave the initial viewport intact. Cleaning changes All,
        # so include its settings in the key without retaining old event masks.
        @lru_cache(maxsize=128)
        def initial_axis(index, name, scale, _exclusions, _panel_size):
            col, valid = session.display_column(index, name, scale)
            limits, local = session.panel_limits(index, name, scale)
            info = plot_axis(col, valid, scale, limits=limits,
                             root=session.masks[index]["All"] if limits is None else None)
            if local:
                info["tubeRange"] = True
            return info

        self.columns = lookup
        self.initial_axis = initial_axis

    def display_column(self, index, name, scale):
        col, valid = self.columns(index, name, scale)
        if scale.startswith(("wsp:log:", "wsp:biex:")):
            # WSP gates use the original saturated transform. It maps the
            # entire overflow to a single endpoint, unsuitable for drawing.
            prepared = self.prepared[index]
            raw = prepared.corrected[:, prepared.sample.detectors.index(name)]
            if scale.startswith("wsp:log:"):
                valid = raw >= float(scale.split(":")[2])
            else:
                lo, hi = transform_axis(np.array([0.,4096.]), scale, inverse=True)
                valid = (raw >= lo) & (raw <= hi)
        return col, valid

    def _signal_probes(self, start, name, scale):
        """Batch only already-cached, unfiltered viewport samples by channel."""
        if scale not in ("logicle", "wide") or (len(self.prepared)-start)*AXIS_PROBE < 131072:
            return {}
        parts = {}
        for i in range(start, len(self.prepared)):
            if self.exclusions[i]:
                continue
            prepared = self.prepared[i]
            probe = self.axis_probes.get(i)
            if probe is None:
                probe = getattr(prepared.corrected, "probe", None)
            if probe is not None:
                parts[i] = probe[:, prepared.sample.detectors.index(name)]
        if sum(map(len,parts.values())) < 131072:
            return {}
        cuts = np.cumsum([len(p) for p in parts.values()])[:-1]
        values = transform_axis(np.concatenate(list(parts.values())), scale)
        return dict(zip(parts, np.split(values, cuts)))

    def panel_limits(self, index, name, scale):
        """Share domains across tubes unless a linear axis would flatten this tube."""
        sample = self.prepared[index].sample
        if sample.channels[sample.detectors.index(name)].role == "time":
            clock = self.prepared[index].time_axis
            if scale == "linear" and clock and "minimum" in clock:
                return (clock["minimum"], clock["maximum"]), False
            return None, False
        if scale.startswith("wsp:"):
            return None, False
        key = name, scale
        extents, bounds = self.panel_axes.get(key, ([], None))
        start = len(extents)
        additions = []
        transformed = self._signal_probes(start, name, scale)
        for i in range(start, len(self.prepared)):
            prepared = self.prepared[i]
            rows = _probe_rows(len(prepared.corrected))
            if self.exclusions[i]:
                # Probe only the cleaned root, never a child gate. If cleaning
                # leaves few rows, sample directly from the retained sequence.
                root = self.masks[i]["All"]
                if self.masks[i].records["All"].count <= AXIS_PROBE or root[rows].sum() < 256:
                    kept = np.flatnonzero(root)
                    rows = kept[_probe_rows(len(kept))]
                else:
                    rows = rows[root[rows]]
            # Gather all channels while each large tube is still warm. Switching
            # axes later must not fault in thousands of scattered pages per tube.
            # The compact copy belongs to this preparation, never to a gate.
            probe = self.axis_probes.get(i)
            if probe is None:
                probe = getattr(prepared.corrected, "probe", None)
            channel = prepared.sample.detectors.index(name)
            axis_sample = getattr(prepared.corrected, "axis_samples", {}).get(channel)
            if (probe is None and axis_sample is None and len(self.prepared) > 1 and not self.exclusions[i]
                    and len(prepared.corrected) > 4 * AXIS_PROBE
                    and sum(p.nbytes for p in self.axis_probes.values())
                    + AXIS_PROBE * len(prepared.sample.channels) * 8 <= AXIS_PROBE_BYTES):
                probe = self.axis_probes[i] = prepared.corrected[rows, :]
            if i in transformed:
                pair = transformed[i], None
            elif (probe is not None or axis_sample is not None) and not self.exclusions[i]:
                raw = probe[:, channel] if probe is not None else axis_sample
                if scale == "log10":
                    raw = raw[raw > 0]
                pair = transform_axis(raw, scale), None
            else:
                pair = self.columns.subset(i, name, scale, rows)
            if pair is None:
                pair = gate_column(prepared, name, scale_rule(scale), rows=rows)
            col, valid = pair
            edges = None
            if len(prepared.corrected) > AXIS_PROBE and not self.exclusions[i]:
                if i not in self.axis_bounds:
                    self.axis_bounds[i] = channel_bounds(prepared.corrected)
                raw_edges = self.axis_bounds[i][:, channel]
                if scale != "log10" or raw_edges[0] > 0:
                    edges = transform_axis(raw_edges, scale)
            def supported(cut, lower):
                # Only a suspicious linear scatter tail needs this check. Count
                # events in bounded blocks, without caching another full column.
                if len(col) == len(prepared.corrected):
                    return False  # The probe already contains every event.
                total = 0
                root = self.masks[i]["All"] if self.exclusions[i] else None
                for start_row in range(0, len(prepared.corrected), 131072):
                    block = slice(start_row, start_row + 131072)
                    raw = prepared.corrected[block, channel]
                    tail = raw < cut if lower else raw > cut
                    if root is not None:
                        tail &= root[block]
                    total += np.count_nonzero(tail)
                    if total > 2:
                        return True
                return False

            scatter = scale == "linear" and prepared.sample.channels[channel].role in ("fsc", "ssc")
            extent = _tube_limits(col if valid is None else col[valid], scale, edges,
                                  scatter_support=supported if scatter else None)
            additions.append(extent)
            if extent is not None:
                bounds = extent if bounds is None else (min(bounds[0], extent[0]), max(bounds[1], extent[1]))
        extents.extend(additions)
        self.panel_axes[key] = extents, bounds
        if bounds is None:
            return None, False
        # Compare robust root ranges, never the current child gate. Keep the
        # union cached so neither import order nor tube switching changes it.
        own = extents[index]
        local = (scale == "linear" and own is not None and
                 bounds[1] - bounds[0] > 6 * (own[1] - own[0]))
        if local:
            bounds = own
        raw = transform_axis(np.array(bounds), scale, inverse=True)
        if np.isfinite(raw).all() and raw[1] > raw[0] and (scale != "log10" or raw[0] > 0):
            return raw, local
        return None, False

    def compute(self, index, gates, exclusion=None, *, packed=False, previous=None, snapshot=None, axis_pool=None):
        def get(name, rule):
            return self.columns(index, name, scale_name(rule))

        def subset(name, rule, rows):
            return self.columns.subset(index, name, scale_name(rule), rows)
        return populations(self.prepared[index], gates, column=get, subset=subset, exclusion=exclusion,
                           packed=packed, previous=previous, snapshot=snapshot, axis_pool=axis_pool,
                           focused_rows=self.focused_rows)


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
        for key in ("wspTime", "wspMatrices", "tubeModes", "exclusions", "tubeGates"):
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
        return plan_for(project, self.panel)

    def evaluate(self, project, *, loaded=None, progress=None, deferred=None, worker_limit=6, publish=True,
                 prefetch_axes=False):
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
            panel_bytes = sum(k[3] for k in key)
            # Also consume existing private snapshots on larger Macs. Analysis
            # can select just one tube from a large prefetched panel. Do not
            # change first render, append, or selected-tube preload policy.
            if (not prefetch_axes and self.gate_store is not None
                    and len(fingerprints) == len(paths) and
                    (panel_bytes >= SHARED_PANEL_BYTES or self.background)):
                store = self.gate_store
            axes = (project["x"] or "FSC-A", project["y"] or "SSC-A")
            prefetch = (prefetch_axes and self.gate_store is not None and panel_bytes >= SHARED_PANEL_BYTES
                        and project["mode"] in ("auto","raw","already","unmixed")
                        and not any(project.get(k) for k in ("residual","wspMatrices","wspTime")))
            if prefetch:
                # Reserve space for new tubes only. Keep the selected tube's
                # full precision display columns and existing storage policy.
                remaining = _viewport_budget(panel_bytes, ram()) - _viewport_bytes(previous.values())
                remaining -= sum(p.nbytes for p in self.axis_probes.values())
                new = sum(k not in previous for k in key)
                preload = PanelPreload(axes, panel_bytes, _probe_rows, max(0,remaining)//max(new,1))
                primary = PanelPreload(axes, panel_bytes, _probe_rows, preload.probe_budget, primary=True)

            def read(path):
                if prefetch and path != paths[selected]:
                    return read_sample(path, preload=preload,
                                       workspace=self.gate_store, expected=fingerprints.get(path))
                current = (primary if prefetch else axes) if path == paths[selected] else ()
                if store is None:
                    return read_sample(path, preload=current) if current else read_sample(path)
                return read_sample(path, preload=current, workspace=store, expected=fingerprints.get(path))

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
            memory = ram()
            if self.gate_store is not None and memory <= 8 << 30:
                # Rebalance on initial load and append. With 8 GiB, share
                # 1 GiB between compact axes and decoded columns, keeping
                # at least 256 MiB for switching tubes and extra markers.
                compact = sum(getattr(s.acquired, "preload_bytes", 0) for s in samples)
                self.columns.resize(max(memory // 32, min(memory // 16, memory // 8 - compact)))
            elif self.gate_store is not None and not self.background and sum(k[3] for k in key) >= 2 << 30:
                # Keep the combined reservation unchanged, including on append.
                borrowed = max(0, _viewport_bytes(samples) - AXIS_PROBE_BYTES)
                self.columns.resize(min(2 << 30, memory // 16) - borrowed)
            if self.background and not prefetch_axes and self.gate_store is not None:
                self.columns.resize(min(self.columns.budget, memory // 64))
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
        # Cleaning another tube may change even the selected tube's viewport.
        if any(old[1] != new[1] for old, new in zip(self.rule_keys, keys)):
            self.panel_axes.clear()
            self.initial_axis.cache_clear()
            self.views.clear()
        self.exclusions = deepcopy(filters)
        self.masks, self.rules, self.rule_keys = masks, deepcopy(rules), keys

    def summary(self, i):
        s = self.panel.samples[i]
        details = self.prepared[i].compensation
        detectors = list(details.get("detectors", []))
        residual = details.get("residual")
        if residual:
            for j, name in enumerate(residual["detectors"]):
                if name not in detectors and any(row[j] != 0 for k,row in enumerate(residual["matrix"]) if k != j):
                    detectors.append(name)
        return dict(file=s.name, sha=s.fingerprint, version=s.version,
                    automatic=automatic_mode(s), matrixSource=details["source"], compensated=detectors,
                    stats=self.summaries[i], acquired=len(s.raw))

    def gate_summary(self, project):
        return self.gate_summaries(project, [project["selected"]])[0]

    def gate_summaries(self, project, indices):
        """Validate a bounded batch before updating any live masks."""
        if (not isinstance(indices, list) or not 1 <= len(indices) <= 4
                or any(type(i) is not int or not 0 <= i < len(self.masks) for i in indices)
                or len(set(indices)) != len(indices)):
            raise AnalysisError("圈门批次无效")
        plan = self._validated_plan(project)
        rules, keys = list(self.rules), list(self.rule_keys)
        pending = []
        for i in indices:
            if (i >= len(project["fingerprints"]) or i >= len(project["paths"])
                    or source_key(Path(project["paths"][i])) != self.key[i]):
                raise AnalysisError("样本列表已变化，请重新应用门树")
            sample = self.panel.samples[i]
            if project["fingerprints"][i] != sample.fingerprint:
                raise AnalysisError("样本指纹与当前门树不一致")
            exclusion = plan.get("exclusions", {}).get(sample.id)
            if self.base[i] != _preparation_key(plan, sample) or self.exclusions[i] != exclusion:
                raise AnalysisError("样本的补偿或清洗设置已变化，请重新应用门树")
            rules[i] = plan.get("sample_gates", {}).get(sample.id, plan["gates"])
            keys[i] = _config_key(rules[i]), _config_key(exclusion)
            if self.rule_keys[i] != keys[i]:
                pending.append(i)
        if pending:
            self._gate_batch(pending, tuple(rules), self.exclusions, tuple(keys), None)
        return [self.summary(i) for i in indices]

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
        plan = self.evaluate(project, deferred=deferred, progress=progress,
                             prefetch_axes=command in ("render","append","appendBatch"))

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
            # Let the Mac refresh once at batch end only if this viewport grew.
            auto, local_axes = {}, []
            if not project.get("fullRange") and not project.get("fitGate"):
                for name in (project["x"], project["y"]):
                    if name and name not in project.get("ranges", {}):
                        limits, local = self.panel_limits(selected, name, project["scales"].get(name, "linear"))
                        if local:
                            local_axes.append(name)
                        if limits is not None:
                            auto[name] = list(limits)
            return dict(samples=[self.summary(i) for i in range(len(project["fingerprints"]), len(self.prepared))],
                        autoLimits=auto, tubeRanges=local_axes)
        if command == "append":
            return self.summary(len(self.prepared)-1)
        if command == "handoff":
            from .handoff import export
            # The handoff joins saved labels to original rows. Recheck source
            # bytes independently even when every display snapshot was warm.
            from hashlib import file_digest
            for key, sample in zip(self.key, self.panel.samples):
                with key[0].open("rb") as stream:
                    if file_digest(stream, "sha256").hexdigest() != sample.fingerprint:
                        raise AnalysisError("源数据已改变，取消导出")
            export(self, plan)
            return {}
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
            transforms = gate_rule(draft, project["scales"])["axis_transforms"]
            self.prepare_display(project, {name: scale_name(rule) for name, rule in transforms.items()})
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
        view = (self.masks[selected].records[focused].token, len(self.prepared),
                _config_key([project[k] for k in ("x","y","scales")]),
                _config_key([project.get(k) for k in ("ranges","fitGate","fullRange")]))
        if point_tokens is not None and view in self.views:
            prior = self.views[view]
            if prior["pointToken"] in point_tokens:
                self.views.move_to_end(view)
                return dict(prior, samples=summaries())
        self.prepare_display(project, {name: project["scales"].get(name, "linear")
                                       for name in (project["x"], project["y"])})
        masks = self.masks[selected]
        record = masks.records[focused]
        count = record.count
        # Share the exact ordered event indices between axis switches and
        # the next child gate. A changed parent always has a new token.
        gate_fit = project.get("fitGate") is True
        if not gate_fit and count == masks.n:
            mask = slice(None)
        elif not gate_fit and count < .75 * masks.n and count * np.dtype(np.intp).itemsize <= 16 << 20:
            if self.focused_rows is None or self.focused_rows[0] is not record.token:
                self.focused_rows = record.token, np.flatnonzero(masks[focused])
            mask = self.focused_rows[1]
        else:
            mask = masks[focused]
        axes = []
        points = np.empty((count, 2), dtype="<f4")
        outside = np.zeros(count, dtype=bool)
        ranges = project.get("ranges", {})
        fit = gate_fit or not project.get("fullRange", False)
        exclusions = _config_key(self.exclusions[selected])
        for i, name in enumerate((project["x"], project["y"])):
            scale = project["scales"].get(name, "linear")
            col, valid = self.display_column(selected, name, scale)
            if gate_fit and (mask if valid is None else mask & valid).any():
                info = plot_axis(col, valid, scale, root=mask, gate_fit=True)
            elif fit and (gate_fit or ranges.get(name) is None):
                info = self.initial_axis(selected, name, scale, exclusions, len(self.prepared))
            else:
                info = plot_axis(col, valid, scale, limits=ranges.get(name))
            axes.append(info)
            # Preserve one XY slot per gate row. Mark offscreen coordinates
            # before float32 rounding so near misses cannot land on an edge.
            low, high = info["low"], info["high"]
            values = col if count == len(col) else col[mask]
            if valid is not None:
                valid = valid if count == len(col) else valid[mask]
            if i == 0:
                bins = np.zeros(HISTOGRAM_BINS, dtype=np.int64)
            for first in range(0, count, 131072):
                rows = slice(first, first + 131072)
                block = values[rows]
                hidden = (block < low) | (block > high)
                if valid is not None:
                    hidden |= ~valid[rows]
                outside[rows] |= hidden
                if i == 0:
                    # numpy already excludes out-of-range values. Only a
                    # transform's invalid placeholders need explicit removal.
                    visible = block[valid[rows]] if valid is not None else block
                    bins += np.histogram(visible, bins=HISTOGRAM_BINS, range=(low, high))[0]
                shown = block - low
                shown /= high - low
                shown[hidden] = -1.
                points[rows, i] = shown
            if i == 0:
                histogram = bins.tolist()
                histogram_piled = int(outside.sum())
        points.tofile(self.directory / "points.f32")
        rows = summaries()
        compensated = set(rows[selected]["compensated"])
        result = dict(axes=axes, histogram=histogram, count=count, pointCount=len(points),
                    piled=int(outside.sum()), histogramPiled=histogram_piled,
                    x=project["x"], y=project["y"], scales=project["scales"],
                    samples=rows,
                    channels=[dict(name=c.detector, marker=c.marker, role=c.role, compensated=c.detector in compensated,
                                   unit=("s" if self.panel.samples[selected].timestep or self.prepared[selected].time_axis else c.unit or "ticks") if c.role == "time" else c.unit)
                              for c in self.panel.samples[0].channels])

        if point_tokens is not None:
            result["pointToken"] = str(uuid4())
            self.views[view] = {k:v for k,v in result.items() if k != "samples"}
            self.views.move_to_end(view)
            while len(self.views) > 6:
                self.views.popitem(last=False)
        self.rendered = True
        return result

    def dispatch(self, message, *, progress=None):
        if message["protocol"] != PROTOCOL:
            raise AnalysisError("请更新应用和分析内核")
        project = message["project"]
        # The WSP importer transfers its session to the foreground bridge.
        # Preserve the interactive cache policy on that handoff.
        self.background = message.get("background") is True and message["command"] != "wsp"
        if message["command"] == "trimCaches":
            self.trim_caches()
            return {}
        if message["command"] == "gateSummary":
            return self.gate_summary(project)
        if message["command"] == "gateSummaries":
            return dict(samples=self.gate_summaries(project, message.get("toolInput")))
        if message["command"] == "groupComparison":
            from .group_comparison import compare
            return compare(message["toolInput"])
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
        if message["command"] in ("assay", "proliferation", "differential", "quality"):
            command = message["command"]
            if command == "assay":
                from .assay import run
            elif command == "proliferation":
                from .proliferation import run
            elif command == "differential":
                from .differential import run
            else:
                from .quality import run
            options = message.get("toolInput")
            if not isinstance(options, dict):
                raise AnalysisError("缺少分析设置")
            self.evaluate(project)
            return {"result": run(self, project, options)}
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
            # A batch worker may inherit several GiB of decoded gate axes
            # from summaries. Keep the active tube, compact preloads and
            # transposed markers. Never trim a rendering session here.
            if (self.background and not self.rendered and opts["kind"] in ("clusters", "statistics")
                    and sum(key[3] for key in self.key) >= 2 << 30):
                self.columns.trim_inactive()
                for i, item in enumerate(self.prepared):
                    if i != self.columns.active and isinstance(item.corrected, ColumnMatrix):
                        item.corrected.trim_decoded(keep_markers=True)
            if "prototype" in message:
                opts["prototype"] = message["prototype"]
            if opts["kind"] == "clusters" and message.get("options"):
                from .reduction import JointPreview
                preview = JointPreview.prepare(view, opts, message["options"], self.umap_cache)
                result = analyze(view, opts, project["scales"], progress=progress, upcoming=preview)
                if preview is not None:
                    preview.publish(self.umap_cache)
                return result
            return analyze(view, opts, project["scales"], progress=progress)
        if message["command"] == "linkPopulation" or (message["command"] == "link" and "toolInput" in message):
            from .linked_rows import link
            return link(self, project, message)
        if message["command"] in ("umap", "link"):
            from . import reduction
            if message["command"] == "umap":
                opts = message["options"]
                view = self.analysis_view(project, opts["indices"], opts["parent"], progress)
                return reduction.fit(view, opts, progress=progress, cache=self.umap_cache)
            # Legacy protocol 2 writers can reuse the filename, never a
            # previous output inode retained by the incremental reader.
            (self.directory / "linked.f32").unlink(missing_ok=True)
            return reduction.link(self, project, message)
        drawing = not self.background and self.rendered and message["command"] in ("render", "preview")
        with rendering(self.large_workspace()) if drawing else nullcontext():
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

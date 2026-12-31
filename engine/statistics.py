"""Batch population statistics. A missing gate is never counted as an empty one."""
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor

import numpy as np

from .cache import ram, worker_budget, yield_to_render
from .som import histogram
from .desktop import transform_axis
from .fcs import AnalysisError, ColumnMatrix

BINS = 1024
_LOG_BINS = np.log(np.arange(1, BINS+1))
_GRAPH = {"mode", "graphGeoMean"}
_RANKS = {"p25", "p75", "percentile", "robustSD", "robustCV"}
_CHANNELS = object()
INTENSITY = {"mean", "median", "graphGeoMean", "mode", "sd", "cv", "robustSD", "robustCV",
             "mad", "madPct", "p25", "p75", "percentile", "minimum", "maximum"}
OVERLAP = {"intersection", "pctReference", "pctTarget"}
FREQUENCY = {"count", "pctParent", "pctGrand", "pctTotal"}


def ratio(value, denominator):
    return float(100 * value / denominator) if denominator else None


def _ranks(raw, percentile):
    """Select all ranks once. Median averages the pair, unlike linear p50."""
    q = [15.87, 25, 75, 84.13, percentile]
    if raw.dtype != np.float64 or len(raw) < 256:
        return float(np.median(raw)), np.percentile(raw, q)
    positions = (len(raw)-1) * (np.asarray(q) / 100.)
    lower = positions.astype(np.intp)
    upper = np.minimum(lower+1, len(raw)-1)
    i, j = (len(raw)-1)//2, len(raw)//2
    selected = np.partition(raw, np.unique(np.r_[lower, upper, i, j]))
    a, b = selected[lower], selected[upper]
    t = positions - lower
    # NumPy's linear percentile interpolates from the nearer endpoint.
    quantiles = np.where(t < .5, a + (b-a)*t, b - (b-a)*(1-t))
    return float(selected[i:j+1].mean()), quantiles


def channel_stats(raw, scale, bounds, percentile, methods, *, plotted=None, previous=None):
    # Keep the original event order for every floating-point reduction.
    item = dict(previous or {})
    if "mean" not in item:
        item["mean"] = float(raw.mean(dtype=float))
    missing = methods - item.keys()
    if missing & _RANKS:
        if "median" not in item:
            item["median"], ranks = _ranks(raw, percentile)
        elif "p25" in item:
            item["percentile"] = float(np.percentile(raw, percentile))
            ranks = None
        else:
            ranks = np.percentile(raw, [15.87, 25, 75, 84.13, percentile])
        if ranks is not None:
            lo, q1, q3, hi, p = ranks
            robust = (hi-lo)/2
            item.update(robustSD=float(robust), robustCV=ratio(robust,item["median"]),
                        p25=float(q1), p75=float(q3), percentile=float(p))
    if "median" not in item:
        item["median"] = float(np.median(raw))
    if missing & {"sd", "cv"}:
        sd = (float(raw.std(dtype=float, ddof=1, mean=np.float64(item["mean"])))
              if len(raw) > 1 else None)
        item.update(sd=sd, cv=ratio(sd,item["mean"]) if sd is not None else None)
    if missing & {"mad", "madPct"}:
        deviations = raw - item["median"]
        np.abs(deviations, out=deviations)
        mad = np.median(deviations, overwrite_input=True)
        item.update(mad=float(mad), madPct=ratio(mad,item["median"]))
        del deviations
    if "minimum" in missing:
        item["minimum"] = float(raw.min())
    if "maximum" in missing:
        item["maximum"] = float(raw.max())
    if missing & _GRAPH:
        # Bin numbers start at 1, so corrected intensities can include negatives.
        left, right = bounds
        if right == left:
            mode = geometric = float(raw[0])
        else:
            width = (right-left)/BINS
            if plotted is None:
                plotted = transform_axis(raw, scale)
            counts = histogram(plotted, BINS, bounds)
            geo_bin = np.exp(np.average(_LOG_BINS, weights=counts))
            centers = left + width * np.array([counts.argmax()+.5, geo_bin-.5])
            mode, geometric = transform_axis(centers,scale,inverse=True)
        item.update(graphGeoMean=float(geometric), mode=float(mode))
    return item


def _batch_rows(n):
    # A bounded slice can reuse an interactive column but never inserts a
    # one-shot statistics column into the tube's display cache.
    return slice(0, n)


def extrema(session, i, col):
    cache = session.extrema[i]
    if col not in cache:
        data = session.prepared[i].corrected
        masks = session.masks[i]
        full = masks.records["All"].count == masks.n
        if full and isinstance(data, ColumnMatrix) and data.bounds is not None and data.unscaled_column(col) is not None:
            cache[col] = tuple(map(float, data.bounds[:, col]))
        else:
            raw = data[_batch_rows(masks.n) if full else masks["All"], col]
            cache[col] = float(raw.min()), float(raw.max())
    return cache[col]


def _stage_rows(source, workspace=None):
    # One sequential copy of a private snapshot. Never populate or evict
    # interactive columns, even when the user has just visited this tube.
    yield_to_render(workspace, source.nbytes)
    try:
        return np.array(source, order="C", copy=True)
    except MemoryError:
        return None  # The ordinary column path needs no staging buffer.


def _prime_tubes(session, columns, methods, percentile, limit):
    """Fuse cold full-tube extrema and scalar metrics before building panel axes."""
    # Keep at most two source buffers and a separate allowance for float64
    # workers (values, partition/deviations and reduction scratch).
    budget = min(256 << 20, ram() // 64)
    jobs = []
    for i, requested in columns.items():
        data = session.prepared[i].corrected
        masks = session.masks[i]
        root = masks.records["All"]
        if (not isinstance(data, ColumnMatrix) or data.bounds is not None
                or root.count != masks.n or masks.n != len(data) or masks.n < 50_000):
            continue
        cached = session.stat_cache[i].get(_CHANNELS, {})
        cold = [c for c in requested if c not in session.extrema[i] and (root.token, c) not in cached]
        if len(cold) < 2 or len(cached) + len(cold) > limit:
            continue
        source = data.unscaled_rows(cold)
        if source is not None and source.nbytes <= budget // 2 and masks.n * 32 <= budget:
            jobs.append((i, root.token, cold, source))
    if not jobs:
        return

    largest = max(len(source) for _, _, _, source in jobs)
    workers = min(worker_budget(largest), budget // (32 * largest))
    workspace = session.large_workspace()

    def calculate(col):
        values = np.ascontiguousarray(block[:, col], dtype=np.float64)
        edges = float(values.min()), float(values.max())
        item = channel_stats(values, "linear", edges, percentile, methods)
        return col, edges, item

    with ThreadPoolExecutor(1, thread_name_prefix="stats_read") as reader, \
            ThreadPoolExecutor(workers, thread_name_prefix="stats") as pool:
        future = reader.submit(_stage_rows, jobs[0][3], workspace)
        for j, (i, token, cold, _) in enumerate(jobs):
            block = future.result()
            future = reader.submit(_stage_rows, jobs[j+1][3], workspace) if j+1 < len(jobs) else None
            if block is None:
                continue
            results = list(pool.map(calculate, cold))
            del block
            # Publish a complete tube on the request thread. None means no
            # graph fields: the true panel bounds are still computed below.
            cache = session.stat_cache[i]
            channels = cache.setdefault(_CHANNELS, OrderedDict())
            for col, edges, item in results:
                session.extrema[i][col] = edges
                channels[token, col] = None, percentile, item


def _tube_metrics(data, columns, axes, masks, gates, percentile, methods, cache, limit):
    """Read each overlapping column once. Cache scalars only, scoped to a mask token."""
    if not columns:
        return [()] * len(gates)
    required = (methods & INTENSITY) | {"mean", "median"}
    # A new reference, channel order or method need not invalidate raw ranks.
    # Only the graph statistics depend on the panel-wide display bounds.
    results = [[] for _ in columns]
    jobs = []
    needed = set()
    for col, axis, items in zip(columns, axes, results):
        graph = axis["scale"], *axis["bounds"]
        pending = []
        for gate in gates:
            key = masks.records[gate].token, col
            item = {}
            if key in cache:
                old_graph, old_p, old = cache[key]
                cache.move_to_end(key)
                item = old.copy()
                if old_graph != graph:
                    for field in _GRAPH:
                        item.pop(field, None)
                if old_p != percentile:
                    item.pop("percentile", None)
            if not required <= item.keys():
                pending.append((gate, len(items), key))
                needed.add(gate)
            items.append(item)
        if pending:
            jobs.append((col, graph, items, pending))
    if not jobs:
        return zip(*results)

    # Share sparse original-row indices and dense masks between readers.
    # Above the budget unpack one temporary mask per worker at a time.
    budget = min(16 << 20, ram() // 512)
    selections = {}
    for gate in gates:
        if gate not in needed:
            continue
        n = masks.records[gate].count
        if n == masks.n:
            selections[gate] = _batch_rows(n)
        elif min(n * np.dtype(np.intp).itemsize, masks.n) <= budget:
            mask = masks[gate]
            rows = np.flatnonzero(mask) if n * np.dtype(np.intp).itemsize < masks.n else mask
            selections[gate] = rows
            budget -= rows.nbytes
            del mask

    def calculate(job):
        col, (scale, left, right), items, pending = job
        total = sum(masks.records[g].count for g, _, _ in pending)
        raw = plotted = None
        if total > masks.n:
            raw = np.ascontiguousarray(data[_batch_rows(masks.n), col])
            if left != right and (scale in ("logicle", "wide") or scale.startswith("wsp:logicle:")):
                scans = sum(masks.records[g].count for g, j, _ in pending
                            if (required - items[j].keys()) & _GRAPH)
                if scans > masks.n:
                    plotted = transform_axis(raw, scale)
        for gate, j, _ in pending:
            rows = selections[gate] if gate in selections else masks[gate]
            values = raw[rows] if raw is not None else np.ascontiguousarray(data[rows, col])
            display = plotted[rows] if plotted is not None and (required - items[j].keys()) & _GRAPH else None
            items[j] = channel_stats(values, scale, (left, right), percentile, methods,
                                     plotted=display, previous=items[j])

    workers = worker_budget(masks.n, len(jobs))
    if workers > 1 and sum(masks.records[g].count for g in needed) >= 50_000:
        with ThreadPoolExecutor(workers, thread_name_prefix="stats") as pool:
            list(pool.map(calculate, jobs))
    else:
        for job in jobs:
            calculate(job)
    # Publish in requested order, only after all reads and transforms succeeded.
    for _, graph, items, pending in jobs:
        for _, j, key in pending:
            cache[key] = graph, percentile, items[j]
            cache.move_to_end(key)
            while len(cache) > limit:
                cache.popitem(last=False)
    return zip(*results)


def summarize(session, opts, scales):
    indices, names, parent = opts["indices"], opts["features"], opts["parent"]
    methods = set(opts.get("methods", INTENSITY | FREQUENCY))
    reference = opts.get("reference")
    extra = opts.get("additionalReferences", [])
    if not isinstance(extra, list) or not all(isinstance(g, str) and g for g in extra):
        raise AnalysisError("参照门列表无效")
    references = ([reference] if reference else []) + extra
    if len(set(references)) != len(references) or (extra and not reference):
        raise AnalysisError("请使用不同的参照门")
    if (not methods or methods - (INTENSITY | OVERLAP | FREQUENCY)
            or methods.intersection(INTENSITY) and not names
            or methods.intersection(OVERLAP) and not reference):
        raise AnalysisError("请选择统计方法、对应通道或参照门")
    percentile = opts.get("percentile", 95)
    if (not indices or any(type(i) is not int or not 0 <= i < len(session.masks) for i in indices)
            or sorted(set(indices)) != indices or type(percentile) not in (int,float)
            or not 0 <= percentile <= 100):
        raise AnalysisError("统计样本或百分位无效")
    gates = list(dict.fromkeys(g for i in indices for g in session.masks[i]))
    if not set(references).issubset(gates):
        raise AnalysisError("项目选中的参照门不存在")
    if not opts.get("allGates"):
        wanted = opts.get("populations", [parent])
        if not wanted or len(wanted) != len(set(wanted)) or not set(wanted) <= set(gates):
            raise AnalysisError("项目选中的门不存在")
        gates = wanted
    columns, data = {}, {}
    for i in indices:
        prepared = session.prepared[i]
        data[i] = prepared.corrected
        columns[i] = [prepared.sample.detectors.index(name) for name in names]
    # Budget about 1 KiB per gate/channel and 1/128 of RAM across tubes.
    limit = min(1024, max(16, ram() // (128 * 1024 * len(session.masks))))
    if (session.background and len(indices) > 1 and len(names) > 1
            and gates == ["All"] and not methods & _GRAPH):
        _prime_tubes(session, columns, methods, percentile, limit)
    axes = []
    for j, name in enumerate(names):
        extremes = [extrema(session,i,columns[i][j])
                    for i in indices if session.masks[i].records["All"].count]
        lo = min((e[0] for e in extremes),default=0.)
        hi = max((e[1] for e in extremes),default=1.)
        scale = scales.get(name, "linear")
        if scale == "log10" and lo <= 0:
            scale = "logicle"
        bounds = transform_axis(np.array([lo,hi]), scale)
        axes.append(dict(scale=scale, bounds=bounds.tolist(), bins=BINS))
    rows = []
    signature = (tuple(names), tuple(references), percentile, frozenset(methods),
                 tuple((a["scale"], *a["bounds"]) for a in axes))
    for i in indices:
        cache = session.stat_cache[i]
        masks = session.masks[i]
        summary = {s["gate_id"]:s for s in session.summaries[i]}
        def token(name):
            return masks.records[name].token if name in masks else None
        refs = tuple(token(ref) for ref in references)
        pending = []
        for gate in gates:
            ancestor = summary[gate]["parent_id"] if gate in masks else None
            grand = summary[ancestor]["parent_id"] if ancestor else None
            key = (signature, gate, token(gate), ancestor, token(ancestor), grand, token(grand),
                   token("All"), refs)
            if key in cache:
                cache.move_to_end(key)
                rows.append(cache[key])
                continue
            row = dict(index=i, gate=gate, count=0, missing=gate not in masks, means=[], medians=[], metrics=[])
            rows.append(row)
            n = summary[gate]["count"] if gate in masks else 0
            for j, ref in enumerate(references):
                # Keep the original fields for single-reference documents.
                item = dict(refMissing=ref not in masks)
                if ref in masks:
                    denominator = summary[ref]["count"]
                    item["refCount"] = denominator
                    if gate in masks:
                        overlap = masks.overlap(gate,ref)
                        item.update(intersection=overlap, pctReference=ratio(overlap,denominator),
                                    pctTarget=ratio(overlap,n))
                if j == 0:
                    row.update(item)
                else:
                    row.setdefault("comparisons", []).append(item)
            if gate not in masks:
                continue
            stat = summary[gate]
            ancestor = stat["parent_id"]
            grand = summary[ancestor]["parent_id"] if ancestor else None
            row.update(count=n, parentGate=ancestor, grandGate=grand,
                       pctParent=stat["pct_parent"], pctTotal=stat["pct_all"],
                       pctGrand=ratio(n,summary[grand]["count"]) if grand else None)
            if not n:
                continue
            pending.append((key, row))
        if not pending:
            continue
        wanted = [row["gate"] for _, row in pending]
        channels = cache.get(_CHANNELS, OrderedDict())
        metrics = _tube_metrics(data[i], columns[i], axes, masks, wanted, percentile, methods, channels, limit)
        for (key, row), items in zip(pending, metrics, strict=True):
            for item in items:
                row["means"].append(item["mean"])
                row["medians"].append(item["median"])
                row["metrics"].append({field: v for field, v in item.items()
                                       if field in methods and field not in ("mean", "median")})
            cache[key] = row
        cache[_CHANNELS] = channels
        cache.move_to_end(_CHANNELS)
        while len(cache) > 512:
            cache.popitem(last=False)
    return dict(rows=rows, cycles=[], profiles=[], statAxes=axes)

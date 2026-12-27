"""Batch population statistics. A missing gate is never counted as an empty one."""
import numpy as np

from .desktop import transform_axis
from .fcs import AnalysisError

BINS = 1024
INTENSITY = {"mean", "median", "graphGeoMean", "mode", "sd", "cv", "robustSD", "robustCV",
             "mad", "madPct", "p25", "p75", "percentile", "minimum", "maximum"}
OVERLAP = {"intersection", "pctReference", "pctTarget"}
FREQUENCY = {"count", "pctParent", "pctGrand", "pctTotal"}


def ratio(value, denominator):
    return float(100 * value / denominator) if denominator else None


def channel_stats(raw, scale, bounds, percentile, methods):
    # Arithmetic and order statistics retain the actual corrected event values.
    item = {"mean": float(raw.mean(dtype=float)), "median": float(np.median(raw))}
    if methods.intersection({"p25", "p75", "percentile", "robustSD", "robustCV"}):
        lo, q1, q3, hi, p = np.percentile(raw, [15.87, 25, 75, 84.13, percentile])
        robust = (hi-lo)/2
        item.update(robustSD=float(robust), robustCV=ratio(robust,item["median"]),
                    p25=float(q1), p75=float(q3), percentile=float(p))
    if methods.intersection({"sd", "cv"}):
        sd = float(raw.std(dtype=float, ddof=1)) if len(raw) > 1 else None
        item.update(sd=sd, cv=ratio(sd,item["mean"]) if sd is not None else None)
    if methods.intersection({"mad", "madPct"}):
        mad = np.median(np.abs(raw-item["median"]))
        item.update(mad=float(mad), madPct=ratio(mad,item["median"]))
    if "minimum" in methods:
        item["minimum"] = float(raw.min())
    if "maximum" in methods:
        item["maximum"] = float(raw.max())
    if methods.intersection({"mode", "graphGeoMean"}):
        # Bin numbers start at 1, so corrected intensities can include negatives.
        left, right = bounds
        if right == left:
            mode = geometric = float(raw[0])
        else:
            width = (right-left)/BINS
            counts = np.histogram(transform_axis(raw,scale), bins=BINS, range=bounds)[0]
            geo_bin = np.exp(np.average(np.log(np.arange(1, BINS+1)), weights=counts))
            centers = left + width * np.array([counts.argmax()+.5, geo_bin-.5])
            mode, geometric = transform_axis(centers,scale,inverse=True)
        item.update(graphGeoMean=float(geometric), mode=float(mode))
    return item


def extrema(session, i, col):
    cache = session.extrema[i]
    if col not in cache:
        raw = session.prepared[i].corrected[:,col][session.masks[i]["All"]]
        cache[col] = float(raw.min()), float(raw.max())
    return cache[col]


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
            mask = masks[gate] if names else None
            for col, axis in zip(columns[i],axes):
                values = data[i][mask,col]
                item = channel_stats(values, axis["scale"], axis["bounds"], percentile, methods)
                row["means"].append(item.pop("mean"))
                row["medians"].append(item.pop("median"))
                row["metrics"].append({key:v for key,v in item.items() if key in methods})
            cache[key] = row
            if len(cache) > 512:
                cache.popitem(last=False)
    return dict(rows=rows, cycles=[], profiles=[], statAxes=axes)

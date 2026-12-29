"""Read-only assays on evaluated event masks and untransformed intensities."""
import math
import sys

import numpy as np

from .fcs import AnalysisError


def _require(ok, message):
    if not ok:
        raise AnalysisError(message)


def _number(value):
    return type(value) in (int, float) and abs(value) <= sys.float_info.max


def _validate(session, o):
    _require(isinstance(o, dict), "Invalid assay / 分析参数无效")
    kind, method = o.get("kind"), o.get("method")
    indices, parent = o.get("indices"), o.get("parent")

    def valid_index(i):
        return type(i) is int and 0 <= i < len(session.masks)

    _require(isinstance(indices, list) and indices and all(map(valid_index, indices))
             and len(set(indices)) == len(indices), "Select samples / 请选择样本")
    _require(isinstance(parent, str) and parent, "Select a population / 请选择群体")
    for key in ("gates", "features"):
        names = o.get(key, [])
        _require(isinstance(names, list) and all(isinstance(v, str) and v for v in names)
                 and len(set(names)) == len(names), "Use distinct gates or channels / 请选择不同的门或通道")
    gates, channels = o.get("gates", []), o.get("features", [])
    _require("All" not in gates and parent not in gates, "Check gate selection / 请检查门选择")
    if kind == "boolean":
        valid = {"AND": 2, "OR": 2, "XOR": 2, "NOT": 1, "patterns": 1}
        _require(isinstance(method, str) and method in valid and valid[method] <= len(gates) <= (1 if method == "NOT" else 8)
                 and not channels, "Check Boolean gates / 请检查布尔组合的门数")
    elif kind in ("mfi", "positive"):
        _require(channels and not gates and valid_index(o.get("reference")),
                 "Select control and channels / 请选择对照和通道")
        if kind == "mfi":
            _require(method in ("median", "mean"), "Choose median or mean / 请选择中位数或均值")
        else:
            p = o.get("percentile")
            _require(method == "percentile" and _number(p) and 0 <= p <= 100,
                     "Use a percentile from 0 to 100 / 百分位应在 0 到 100 之间")
    elif kind == "absolute":
        _require(not channels and ((method == "volume" and not gates) or (method == "beads" and len(gates) == 1)),
                 "Check counting method / 请检查计数方式和微球门")
        for key in ["volume", "dilution"] + (["beadsAdded"] if method == "beads" else []):
            _require(_number(o.get(key)) and o[key] > 0, "Use positive counting inputs / 计数参数须为正数")
    elif kind == "apoptosis":
        if method == "gates":
            _require(len(gates) == 4 and not channels, "Choose four quadrants / 请选择四个象限门")
        else:
            cuts = o.get("cuts")
            _require(method == "cuts" and not gates and len(channels) == 2
                     and isinstance(cuts, list) and len(cuts) == 2 and all(map(_number, cuts)),
                     "Choose two channels and cutoffs / 请选择两个通道并填写阈值")
    else:
        raise AnalysisError("Unknown assay / 未知分析类型")
    if channels:
        signals = {ch.detector for ch in session.prepared[indices[0]].sample.channels if ch.role == "signal"}
        _require(set(channels) <= signals, "Unknown signal channel / 信号通道不存在")


def _values(session, i, mask, name):
    prepared = session.prepared[i]
    return prepared.corrected[mask, prepared.sample.detectors.index(name)]


def _reference(session, o):
    i = o["reference"]
    masks = session.masks[i]
    if o["parent"] not in masks:
        return None, {}
    parent = masks[o["parent"]]
    n = int(parent.sum())
    values = {}
    if n:
        for ch in o["features"]:
            raw = _values(session, i, parent, ch)
            if o["kind"] == "positive":
                values[ch] = float(np.percentile(raw, o["percentile"]))
            else:
                values[ch] = _mfi(raw, o["method"])
    return n, values


def _mfi(values, method):
    return float(np.median(values) if method == "median" else np.mean(values, dtype=float))


def _boolean(masks, parent, gates, method):
    # The first gate is the most significant bit. One pass per gate, not
    # one full-length event mask for each of up to 256 possible patterns.
    if method == "patterns":
        code = np.zeros(int(parent.sum()), dtype=np.uint8)
        for gate in gates:
            code <<= 1
            code |= masks[gate][parent]
        counts = np.bincount(code, minlength=1 << len(gates))
        for key, count in enumerate(counts):
            pattern = format(key, f"0{len(gates)}b").replace("0", "-").replace("1", "+")
            yield pattern, int(count)
        return

    inside = masks[gates[0]].copy()
    if method == "NOT":
        np.logical_not(inside, out=inside)
    else:
        op = {"AND": np.logical_and, "OR": np.logical_or, "XOR": np.logical_xor}[method]
        for gate in gates[1:]:
            op(inside, masks[gate], out=inside)
    inside &= parent
    yield method, int(inside.sum())


def _quadrants(session, i, parent, o):
    # Order: Annexin V-/dye-, +/-, +/+, -/+. Existing gates must partition
    # the chosen population. Never silently renormalize incomplete quadrants.
    if o["method"] == "gates":
        seen = np.zeros_like(parent)
        counts = []
        for gate in o["gates"]:
            mask = session.masks[i][gate]
            if np.any(mask & (~parent | seen)):
                return None
            seen |= mask
            counts.append(int(mask.sum()))
        return counts if np.array_equal(seen, parent) else None
    a, b = (_values(session, i, parent, name) >= cut for name, cut in zip(o["features"], o["cuts"]))
    both = int(np.count_nonzero(a & b))
    na, nb = int(a.sum()), int(b.sum())
    return [len(a) - na - nb + both, na - both, both, nb - both]


def run(session, project, options):
    """Called after Session.evaluate(project). Missing metrics are omitted, never NaN."""
    o = options
    _validate(session, o)
    kind, method, parent = o["kind"], o["method"], o["parent"]
    gates = o.get("gates", [])
    rows = []
    comparison = kind in ("mfi", "positive")
    if comparison:
        ref_n, refs = _reference(session, o)

    for i in o["indices"]:
        masks = session.masks[i]
        missing = [g for g in [parent, *gates] if g not in masks]
        mask = masks[parent] if parent in masks else None
        n = int(mask.sum()) if mask is not None else None

        def add(item, status=None, **metrics):
            metrics["parent_n"] = n
            if "count" in metrics and metrics["count"] is not None and n:
                metrics["pct_parent"] = 100 * metrics["count"] / n
            values = {k: v for k, v in metrics.items() if v is not None}
            _require(all(math.isfinite(v) for v in values.values()),
                     "Result out of range / 结果超出数值范围")
            rows.append(dict(index=i, item=item, status=status or ("ok" if n else "empty"),
                             missing=missing, values=values))

        if missing and not comparison:
            add(method, "missing")
        elif kind == "boolean":
            for label, count in _boolean(masks, mask, gates, method):
                add(label, count=count)
        elif comparison:
            for channel in o["features"]:
                ref = refs.get(channel)
                status = ("missing" if missing else "missingControl" if ref_n is None
                          else "emptyControl" if not ref_n else None)
                if kind == "mfi":
                    value = _mfi(_values(session, i, mask, channel), method) if n else None
                    paired = value is not None and ref is not None
                    add(channel, status or ("zeroControl" if n and ref == 0 else None),
                        mfi=value, reference_mfi=ref, reference_n=ref_n,
                        delta_mfi=value - ref if paired else None,
                        ratio=value / ref if paired and ref != 0 else None)
                else:
                    count = None
                    if ref is not None and n is not None:
                        count = int(np.count_nonzero(_values(session, i, mask, channel) > ref))
                    add(channel, status, threshold=ref, reference_n=ref_n, count=count)
        elif kind == "absolute":
            # Beads are counted in their own gate, not inside the cell gate.
            if method == "beads":
                beads = masks[gates[0]]
                b = int(beads.sum())
                if not b or np.any(mask & beads):
                    add(method, "overlap" if b else "noBeads", bead_n=b)
                    continue
                estimate = (n / b) * o["beadsAdded"]
            else:
                b, estimate = None, n
            add(method, bead_n=b, events_per_uL=estimate / o["volume"] * o["dilution"])
        else:
            counts = _quadrants(session, i, mask, o)
            if counts is None:
                add(method, "partition")
                continue
            for label, count in zip(("A-D-", "A+D-", "A+D+", "A-D+"), counts):
                add(label, count=count)
            add("Annexin V+", count=counts[1] + counts[2])
    return {"rows": rows}

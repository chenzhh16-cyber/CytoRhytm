"""Read-only acquisition screening and exploration of per-tube statistics."""
import numpy as np

from .cleaning import acquisition
from .fcs import AnalysisError


def _screen(prepared, index, channel, requested):
    sample = prepared.sample
    if channel not in sample.detectors or any(
            c.role == "time" and c.detector == channel for c in sample.channels):
        raise AnalysisError("请选择非时间通道 / Select a non-time channel")
    values = prepared.corrected[:, sample.detectors.index(channel)]
    n = len(values)
    row = dict(index=index, total=n, unit="index", issues=[], bins=[])
    if not n:
        row["issues"].append("empty")
        return row
    issues = row["issues"]
    # Never sort a restarted clock. Adjacent instrument runs could overlap.
    limit = min(requested, max(1, n // 30))
    clocks = sum(c.role == "time" for c in sample.channels)
    timed = False
    clock_floor = 0.0
    if clocks != 1:
        issues.append("noTime" if clocks == 0 else "ambiguous")
    else:
        clock, _, unit = acquisition(prepared)
        if not np.isfinite(clock).all():
            issues.append("invalidTime")
        elif np.any(clock[1:] < clock[:-1]):
            issues.append("reversed")
        elif clock[-1] == clock[0]:
            issues.append("flatTime")
        else:
            # Coarsen when the clock resolution is lower than requested.
            distinct = 1 + np.count_nonzero(clock[1:] > clock[:-1])
            limit = min(limit, max(1, distinct // 4))
            # At a quantized boundary one bin may contain an extra clock tick,
            # especially at the inclusive final edge of the acquisition.
            clock_floor = n / distinct
            edges = np.linspace(clock[0], clock[-1], limit + 1)
            timed = bool(np.all(np.diff(edges) > 0))
            if timed:
                row["unit"] = unit
                cuts = np.r_[0, np.searchsorted(clock, edges[1:-1]), n]
            else:
                issues.append("invalidTime")
    if not timed:
        cuts = np.linspace(0, n, limit + 1, dtype=int)
        edges = cuts + 0.5
    if limit < 5:
        issues.append("fewBins")
    counts = np.diff(cuts)
    baseline = np.median(counts[counts > 0])
    spread = max(np.sqrt(baseline), 1.4826 * np.median(abs(counts[counts > 0] - baseline)))
    for j, (lo, hi) in enumerate(zip(cuts, cuts[1:])):
        count = int(hi - lo)
        flags = []
        start, end = map(float, edges[j:j+2])
        item = dict(start=start, end=end, count=count, flags=flags)
        if timed:
            item["rate"] = count / (end - start)
            if not count:
                flags.append("gap")
            elif limit >= 5 and abs(count - baseline) > max(4 * spread, clock_floor):
                flags.append("low" if count < baseline else "high")
        if count:
            q1, center, q3 = np.percentile(values[lo:hi], [25, 50, 75])
            item.update(q1=float(q1), median=float(center), q3=float(q3))
        row["bins"].append(item)
    # Ignore noisy medians from sparse intervals when estimating signal drift.
    valid = [b for b in row["bins"] if b["count"] >= 20]
    if len(valid) >= 5:
        medians = np.array([b["median"] for b in valid])
        center = np.median(medians)
        tolerance = max(4 * 1.4826 * np.median(abs(medians - center)),
                        0.5 * np.median([b["q3"] - b["q1"] for b in valid]))
        for b in valid:
            if abs(b["median"] - center) > tolerance:
                b["flags"].append("shift")
    elif limit >= 5:
        issues.append("sparse")
    return row


def _ranks(values):
    """Average ties within each pair's common observations."""
    _, inverse, counts = np.unique(values, return_inverse=True, return_counts=True)
    return (np.cumsum(counts) - (counts - 1) / 2)[inverse]


def _center(x):
    # Bounded inputs for both the dot products and the SVD.
    scale = np.max(np.abs(x), axis=0)
    scaled = x / np.where(scale > 0, scale, 1)
    return scaled - scaled.mean(axis=0)


def _correlate(x, y, rank):
    valid = np.isfinite(x) & np.isfinite(y)
    n = int(valid.sum())
    item = dict(n=n)
    if n < 3:
        return item
    x, y = x[valid], y[valid]
    if x.min() == x.max() or y.min() == y.max():
        return item
    if rank:
        x, y = _ranks(x), _ranks(y)
    x, y = _center(x), _center(y)
    r = (x @ y) / (np.linalg.norm(x) * np.linalg.norm(y))
    item["r"] = float(np.clip(r, -1, 1))
    return item


def _pca(data):
    # Use complete cases only. A wholly missing or constant feature should
    # not invalidate usable features, but report every excluded column.
    keep = [i for i, x in enumerate(data.T) if len(np.unique(x[np.isfinite(x)])) > 1
            and np.isfinite(x).sum() >= 3]
    complete = np.isfinite(data[:, keep]).all(axis=1)
    if complete.sum() >= 3:
        keep = [i for i in keep if data[complete, i].max() > data[complete, i].min()]
    result = dict(features=keep, rows=np.flatnonzero(complete).tolist(),
                  variance=[], scores=[], weights=[])
    if len(keep) < 2 or complete.sum() < 3:
        return result
    centered = _center(data[complete][:, keep])
    z = centered / centered.std(axis=0, ddof=1)
    u, s, vt = np.linalg.svd(z, full_matrices=False)
    # Align the sign with the largest absolute coefficient for stable labels.
    axes = min(2, int(np.sum(s > s[0] * max(z.shape) * np.finfo(float).eps)))
    signs = np.sign(vt[np.arange(axes), np.argmax(abs(vt[:axes]), axis=1)])
    result.update(variance=((s[:axes] ** 2) / (s @ s)).tolist(),
                  scores=(u[:, :axes] * s[:axes] * signs).tolist(),
                  weights=(vt[:axes].T * signs).tolist())
    return result


def run(session, project, options):
    """Options carry only the selected columns since Bridge omits saved reports."""
    if not isinstance(options, dict):
        raise AnalysisError("参数无效 / Invalid options")
    mode = options.get("mode")
    if mode == "acquisition":
        channel = options.get("channel")
        bins = options.get("bins", 50)
        if type(bins) is not int or not 5 <= bins <= 200 or not isinstance(channel, str):
            raise AnalysisError("通道或分箱数无效 / Invalid channel or bin count")
        return dict(tubes=[_screen(p, i, channel, bins) for i, p in enumerate(session.prepared)])
    indices, matrix = options.get("indices"), options.get("matrix")
    if (mode not in ("pearson", "spearman", "pca") or not isinstance(indices, list)
            or not all(type(i) is int and 0 <= i < len(session.prepared) for i in indices)
            or len(set(indices)) != len(indices) or len(indices) < 3
            or not isinstance(matrix, list) or len(matrix) != len(indices)
            or not isinstance(matrix[0], list) or not 2 <= len(matrix[0]) <= 32
            or not all(isinstance(row, list) and len(row) == len(matrix[0])
                       and all(x is None or type(x) in (float, int) for x in row) for row in matrix)):
        raise AnalysisError("请选择至少 3 管、2–32 项指标 / Select ≥3 tubes and 2–32 metrics")
    data = np.array(matrix, dtype=float)
    if np.isinf(data).any():
        raise AnalysisError("统计值无效 / Invalid statistic")
    if mode == "pca":
        return dict(pca=_pca(data))
    pairs = []
    for i, x in enumerate(data.T):
        for j in range(i + 1, data.shape[1]):
            pairs.append(dict(x=i, y=j, **_correlate(x, data[:, j], mode == "spearman")))
    return dict(pairs=pairs)

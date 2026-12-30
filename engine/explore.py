"""Per-population statistics, pooled clustering, and exploratory DNA histograms."""
import numpy as np

from .fcs import AnalysisError
from .reduction import select_rows


def _cycle(values, center=None):
    """Two Gaussian peaks + Gaussian-blurred uniform S, on the linear DNA axis."""
    from scipy.optimize import least_squares
    from scipy.special import ndtr

    positive = values[values > 0]
    result = dict(total=len(values), valid=False)
    if len(positive) < 300:
        return result
    # Automatic mode expects the dominant peak to be G0/G1. A manual center
    # constrains this fit without changing gates or the underlying FCS values.
    if center is None:
        counts, edges = np.histogram(positive, bins=192, range=(0, np.percentile(positive, 99.5)))
        center = float(edges[counts.argmax()] + edges[1]/2)
    if not np.isfinite(center) or center <= 0:
        return result
    low, high = center*.65, center*2.45
    hist, edges = np.histogram(positive, bins=180, range=(low, high))
    n = int(hist.sum())
    if n < 300 or n < .65*len(values):
        return result
    x = (edges[1:]+edges[:-1])/(2*center)
    result.update(bins=hist.tolist(), included=n, low=low, high=high)

    def model(params):
        mu, ratio, cv1, cv2, a, b, c = params
        m2 = mu*ratio
        sd1, sd2 = mu*cv1, m2*cv2
        z1, z2 = (x-mu)/sd1, (x-m2)/sd2
        blur = (sd1+sd2)/2
        s = ndtr((x-mu)/blur)-ndtr((x-m2)/blur)
        parts = np.array([np.exp(-.5*z1*z1), s, np.exp(-.5*z2*z2)])
        return parts / parts.sum(axis=1, keepdims=True) * (np.array([a,b,c])*n)[:, None]

    opt = least_squares(lambda params: (model(params).sum(axis=0)-hist) / np.sqrt(hist+4),
                        [1,2,.045,.04,.55,.25,.20],
                        bounds=([.88,1.85,.012,.012,0,0,0],[1.12,2.15,.12,.12,1,1,1]),
                        max_nfev=300)
    parts = model(opt.x)
    total = parts.sum(axis=0)
    residual = float(np.abs(hist-total).sum()/n)
    fractions = parts.sum(axis=1) / max(1, parts.sum())
    if (not opt.success or residual > .32 or fractions[0] < .1 or fractions[2] < .025
            or np.any(opt.active_mask[:4])):
        return result
    return dict(result, valid=True, fit=total.tolist(), fractions=(fractions*100).tolist(),
                peaks=[float(center*opt.x[0]),float(center*opt.x[0]*opt.x[1])],
                residual=residual)


def analyze(session, opts, scales=None, *, progress=None, upcoming=None):
    kind, names = opts["kind"], opts["features"]
    if (kind not in ("statistics", "clusters", "cycle") or (not names and kind != "statistics")
            or len(set(names)) != len(names) or not set(names) <= set(session.panel.detectors)):
        raise AnalysisError("分析通道无效")
    if kind == "statistics":
        from .statistics import summarize
        return summarize(session, opts, scales or {})
    if kind == "clusters":
        from .clustering import cluster
        return cluster(session, opts, progress=progress, upcoming=upcoming)
    select_rows(session, dict(opts, limit=0))
    parent, indices = opts["parent"], opts["indices"]
    if len(names) != 1 or not opts.get("confirmed"):
        raise AnalysisError("请选择单个 DNA 通道并确认单细胞门")
    cycles = []
    for i in indices:
        prepared = session.prepared[i]
        mask = session.masks[i][parent]
        columns = [prepared.sample.detectors.index(name) for name in names]
        # Use compensated, untransformed units for all intensity statistics.
        values = prepared.corrected[np.ix_(mask,columns)]
        cycles.append(dict(index=i, **_cycle(values[:,0],opts.get("center"))))
    return dict(rows=[],cycles=cycles,profiles=[])

"""Non-destructive acquisition exclusions, always in original row space."""
import numpy as np

from .analysis import fields, number
from .fcs import AnalysisError


def acquisition(prepared):
    sample = prepared.sample
    times = [c for c in sample.channels if c.role == "time"]
    if not times:
        return np.arange(1, len(sample.raw)+1, dtype=float), None, "index"
    if len(times) != 1:
        raise AnalysisError("Time 通道不唯一")
    channel = times[0]
    unit = "s" if prepared.time_axis or sample.timestep else (channel.unit or "ticks")
    return prepared.corrected[:, channel.number-1], channel.detector, unit


def retained(prepared, exclusion):
    keep = np.ones(len(prepared.values), dtype=bool)
    if exclusion is None:
        return keep
    fields(exclusion, {"channel", "intervals"}, "清洗范围", ["intervals"])
    clock, channel, _ = acquisition(prepared)
    if channel != exclusion.get("channel") or not isinstance(exclusion["intervals"], list):
        raise AnalysisError("清洗时间轴与样本不一致")
    for pair in exclusion["intervals"]:
        if not isinstance(pair, list) or len(pair) != 2:
            raise AnalysisError("清洗区间无效")
        a,b = (number(v, "清洗边界") for v in pair)
        if a > b:
            raise AnalysisError("清洗区间无效")
        keep &= (clock < a) | (clock > b)
    return keep


def profile(session, project, name):
    i = project["selected"]
    prepared = session.prepared[i]
    x, channel, unit = acquisition(prepared)
    if not len(x) or name not in prepared.sample.detectors:
        raise AnalysisError("请选择非空样本和有效通道")
    y = prepared.corrected[:,prepared.sample.detectors.index(name)]
    reversed_time = channel is not None and bool(np.any(x[1:] < x[:-1]))
    order = np.argsort(x, kind="stable") if reversed_time else None
    clock = x[order] if reversed_time else np.ascontiguousarray(x)
    clock.astype("<f8",copy=False).tofile(session.directory / "acquisition.f64")
    # Summaries aid visual inspection only. Counts and masks use actual times.
    n = min(200, max(1, len(x)//30)) if clock[-1] > clock[0] else 1
    edges = np.linspace(clock[0], clock[-1], n+1)
    cuts = np.r_[0, np.searchsorted(clock,edges[1:-1]), len(clock)]
    trace = []
    for lo,hi in zip(cuts,cuts[1:]):
        rows = order[lo:hi] if reversed_time else slice(lo, hi)
        trace.append(np.percentile(y[rows], [10,50,90]).tolist() if lo < hi else [])
    return dict(channel=channel, unit=unit, count=len(x), low=float(clock[0]), high=float(clock[-1]),
                counts=np.diff(cuts).tolist(), trace=trace, reversed=reversed_time)

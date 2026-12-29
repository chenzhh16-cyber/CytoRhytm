"""Dye dilution on corrected linear channels, using shared log-midpoint gates.

Suggestions are provisional. A user must identify the undivided peak, check
the gate and confirm the template before any sample gets proliferation indices.
Quality cutoffs are conservative heuristics for resolved peaks, not a mixture fit.
"""
import numpy as np

from .fcs import AnalysisError


def _suggest(logs):
    # Use the brightest supported mode, not the most abundant generation. Ignore
    # isolated bright events. The position alone cannot establish G0 identity.
    lo, hi = np.quantile(logs, [.002, .998])
    if hi - lo > 16:
        return None
    edges = np.arange(lo - .5, hi + .55, .04)
    hist, _ = np.histogram(logs, edges)
    kernel = np.exp(-.5 * (np.arange(-7, 8) / 2.25)**2)
    smooth = np.convolve(hist, kernel, mode="same")
    peaks = np.flatnonzero((smooth[1:-1] > smooth[:-2]) & (smooth[1:-1] >= smooth[2:])) + 1
    modes = []
    for k in peaks[::-1]:
        x = edges[k] + .02
        if smooth[k] < max(6, .003 * len(logs)) or (modes and modes[-1] - x < .62):
            continue
        nearby = logs[np.abs(logs - x) < .28]
        if len(nearby) >= max(12, .01 * len(logs)):
            modes.append(float(np.median(nearby)))
    if not modes:
        return None
    # Refine spacing from visible adjacent generations. A single control peak
    # supplies an anchor only. Start with exact halving in that case.
    spacing = 1.
    if len(modes) > 1 and .80 <= modes[0] - modes[1] <= 1.18:
        spacing = modes[0] - modes[1]
    offsets = np.array([modes[0] - x for x in modes])
    numbers = np.rint(offsets / spacing)
    if len(modes) > 1:
        spacing = float(numbers @ offsets / (numbers @ numbers))
    if not (.77 <= spacing <= 1.20) or np.max(np.abs(numbers * spacing - offsets)) > .18:
        return None
    return dict(center=2.**modes[0], ratio=2.**spacing, last=min(10, int(numbers[-1])))


def _indices(counts):
    """Back-calculate precursor equivalents, assuming binary division and equal recovery."""
    generations = np.arange(len(counts))
    precursors = counts / np.exp2(generations)
    initial = float(precursors.sum())
    divided = float(precursors[1:].sum())
    divisions = float(generations @ precursors)
    return dict(counts=counts.tolist(), percentages=(counts * (100. / counts.sum())).tolist(),
                precursors=precursors.tolist(), percentDivided=100 * divided / initial,
                divisionIndex=divisions / initial, proliferationIndex=divisions / divided if divided else None,
                expansionIndex=int(counts.sum()) / initial)


def _classify(row, logs, template):
    # Ties at an internal midpoint go to the dimmer generation. Do not clamp
    # tails or nonpositive events into G0 or the last generation.
    step = np.log2(template["ratio"])
    positions = (np.log2(template["center"]) - logs) / step
    last = template["last"]
    remote = np.count_nonzero((positions < -.75) | (positions > last + .75))
    positions = positions[(positions >= -.5) & (positions < last + .5)]
    row["included"] = n = len(positions)
    if n < 300 or n < .95 * row["total"]:
        return "coverage"
    if remote >= max(10, .01 * row["total"]):
        return "outside"
    generation = np.floor(positions + .5).astype(int)
    counts = np.bincount(generation, minlength=last + 1)
    distance = np.abs(positions - generation)
    # Peaks must be centered and narrow, with little density at boundaries.
    # A small tail of G0 crossing one boundary is not proof of division.
    row["borderPercent"] = 100. * int(np.count_nonzero(distance > .38)) / n
    if row["borderPercent"] > 10:
        return "overlap"
    if counts[1:].sum() and np.count_nonzero((generation > 0) & (distance <= .24)) < 10:
        return "weak"
    for i, count in enumerate(counts):
        if count < max(10, .005 * n):
            continue
        band = positions[generation == i] - i
        if abs(np.median(band)) > .14:
            return "offset"
        if np.count_nonzero(np.abs(band) <= .24) < .68 * count:
            return "overlap"
    row["metrics"] = _indices(counts)
    return None


def _sample(session, i, parent, channel, template):
    row = dict(index=i, total=0, positive=0)
    if parent not in session.masks[i]:
        return dict(row, reason="missing")
    prepared = session.prepared[i]
    sample = prepared.sample
    col = sample.detectors.index(channel)
    mask = session.masks[i][parent]
    values = prepared.corrected[mask, col]
    row["total"] = len(values)
    if not len(values):
        return dict(row, reason="empty")
    if not np.isfinite(values).all():
        return dict(row, reason="nonfinite")
    logs = np.log2(values[values > 0].astype(float, copy=False))
    row["positive"] = len(logs)
    if len(logs):
        lo, hi = np.quantile(logs, [.001, .999])
        # Only the display is trimmed. All events participate in QC.
        bins, edges = np.histogram(logs, bins=256, range=(lo - .7, hi + .7))
        row.update(low=float(edges[0]), high=float(edges[-1]), bins=bins.tolist())
    if len(values) < 300:
        return dict(row, reason="few")
    if len(logs) < 300 or len(logs) < .95 * len(values):
        return dict(row, reason="positive")
    # Inspect acquisition units before compensation can spread a clipped peak.
    ceiling = sample.channels[col].value_range
    if ceiling > 1 and np.count_nonzero(sample.raw[mask, col] >= ceiling - 1) > .02 * len(values):
        return dict(row, reason="saturation")
    if template is None:
        row["suggestion"] = _suggest(logs)
        if row["suggestion"] is None:
            row["reason"] = "ambiguous"
    else:
        row["reason"] = _classify(row, logs, template)
    return row


def run(session, project, options):
    """Preview a single sample, or apply one confirmed template across tubes."""
    indices = options.get("indices")
    parent, channel = options.get("parent"), options.get("channel")
    if (not isinstance(indices, list) or not indices
            or any(type(i) is not int or not 0 <= i < len(session.prepared) for i in indices)
            or indices != sorted(set(indices)) or not isinstance(parent, str) or not parent):
        raise AnalysisError("Invalid sample or gate / 样本或门无效")
    if channel not in [c.detector for c in session.panel.samples[0].channels if c.role == "signal"]:
        raise AnalysisError("Choose a fluorescence channel / 请选择荧光通道")
    template = options.get("template")
    if template is None:
        if len(indices) != 1 or options.get("confirmed"):
            raise AnalysisError("Preview one sample / 请选择单管预览")
    else:
        if not isinstance(template, dict) or options.get("confirmed") is not True:
            raise AnalysisError("Confirm gate and G0 / 请确认门和 G0")
        center, ratio, last = (template.get(k) for k in ("center", "ratio", "last"))
        if (type(center) not in (int, float) or not 1e-100 <= center <= 1e100
                or type(ratio) not in (int, float) or not 1.7 <= ratio <= 2.3
                or type(last) is not int or not 0 <= last <= 10):
            raise AnalysisError("Invalid peak settings / 峰位设置无效")
    return dict(rows=[_sample(session, i, parent, channel, template) for i in indices])

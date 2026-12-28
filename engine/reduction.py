"""Offline UMAP fits and source-row lookup. MLX is only imported on fit."""
from contextlib import redirect_stdout
import sys
from time import perf_counter

import numpy as np

from .cache import ColumnCache, Masks
from .fcs import AnalysisError
from .gates import gate_column

SEED = 42


def integer(value, lo, hi, name):
    if type(value) is not int or not lo <= value <= hi:
        raise AnalysisError(f"{name} must be an integer in {lo}…{hi}")
    return value


def select_rows(session, options):
    indices, parent, limit = (options[k] for k in ("indices", "parent", "limit"))
    if (not indices or len(set(indices)) != len(indices) or indices != sorted(indices)
            or any(type(i) is not int or not 0 <= i < len(session.masks) for i in indices)
            or any(parent not in session.masks[i] for i in indices) or type(limit) is not int or limit < 0):
        raise AnalysisError("样本或父门无效")
    # Keep just one tube's unpacked parent and row indices live at a time.
    counts = [m.records[parent].count if isinstance(m, Masks) else np.count_nonzero(m[parent])
              for m in (session.masks[i] for i in indices)]
    available = sum(counts)
    # Balanced preview. Redistribute unused quota from small populations.
    target = min(available, limit) if limit else available
    per_tube = integer(options.get("perTube", 0), 0, 2**31-1, "Per-tube N")
    explicit = options.get("tubeLimits")
    if explicit is not None:
        if per_tube or not isinstance(explicit,list) or len(explicit) != len(counts):
            raise AnalysisError("各管事件数与所选样本不匹配")
        quotas = [min(size,integer(v,0,2**31-1,"Tube N")) for size,v in zip(counts,explicit)]
        target = sum(quotas)
    elif per_tube:
        quotas = [min(size,per_tube) for size in counts]
        target = sum(quotas)
    else:
        if target < sum(bool(n) for n in counts):
            raise AnalysisError("抽样量小于非空样本数")
        quotas = [0] * len(counts)
        remaining = target
        for j, slot in enumerate(sorted(range(len(counts)), key=counts.__getitem__)):
            quotas[slot] = min(counts[slot], remaining // (len(counts)-j))
            remaining -= quotas[slot]
    keys = np.empty((target, 2), dtype="<u4")
    rng = np.random.default_rng(integer(options.get("seed", SEED), 0, 2**31-1, "Seed"))
    start = 0
    for index, count in zip(indices, quotas):
        if not count:
            continue
        row = np.flatnonzero(session.masks[index][parent])
        if count < len(row):
            row = np.sort(rng.choice(row, count, replace=False))
        keys[start:start+count, 0] = index
        keys[start:start+count, 1] = row
        start += count
    return keys, available


def gather(session, keys, names, gate=None, transform="logicle", *, dtype="<f4", progress=None):
    """Aligned columns at immutable (sample index, original row) pairs."""
    if transform not in ("logicle", "asinh", "wide", "linear"):
        raise AnalysisError("Invalid signal transform")
    scales = {c.detector: transform if c.role == "signal" else "linear"
              for c in session.panel.samples[0].channels}
    if not set(names) <= scales.keys():
        raise AnalysisError("UMAP 通道或门无效")
    values = np.empty((len(keys), len(names) + int(gate is not None)), dtype=dtype)
    if len(keys) == 0 or keys[-1, 0] >= len(session.masks) or np.any(keys[1:, 0] < keys[:-1, 0]):
        raise AnalysisError("UMAP 样本索引无效")
    boundaries = np.r_[0, np.flatnonzero(keys[1:, 0] != keys[:-1, 0]) + 1, len(keys)]
    tubes = keys[boundaries[:-1], 0]
    if progress:
        progress("features", 0, len(tubes) * len(names))
    for tube, i in enumerate(tubes):
        lo, hi = boundaries[tube:tube+2]
        rows = keys[lo:hi, 1]
        mask = session.masks[i]
        size = mask.n if isinstance(mask, Masks) else len(mask["All"])
        if rows[-1] >= size or np.any(rows[1:] <= rows[:-1]):
            raise AnalysisError("UMAP 事件索引无效")
        for j, name in enumerate(names):
            # Avoid a second transform when link() uses X as its color column.
            if name in names[:j]:
                values[lo:hi, j] = values[lo:hi, names.index(name)]
                if progress:
                    progress("features", tube * len(names) + j + 1, len(tubes) * len(names))
                continue
            scale = scales[name]
            if len(rows) < .75 * size and isinstance(session.columns, ColumnCache):
                subset = session.columns.subset(int(i), name, scale, rows)
                if subset is None:
                    from .desktop import scale_rule
                    subset = gate_column(session.prepared[i], name, scale_rule(scale), rows=rows)
                values[lo:hi, j] = subset[0]
            else:
                col, _ = session.columns(int(i), name, scale)
                values[lo:hi, j] = col[rows]
            if progress:
                progress("features", tube * len(names) + j + 1, len(tubes) * len(names))
        if gate is not None:
            if gate not in session.masks[i]:
                raise AnalysisError("UMAP 通道或门无效")
            values[lo:hi, -1] = session.masks[i][gate][rows]
    if not np.isfinite(values).all():
        raise AnalysisError("UMAP 通道具有非有限数值")
    return values


def embed(values, *, neighbors, epochs, min_dist, seed, spread=1., learning_rate=1., negative_sample_rate=5,
          progress=None):
    try:
        import mlx.core as mx
        from mlx_vis import UMAP
    except ImportError as exc:
        raise AnalysisError(f"MLX import failed: {exc} ({exc.__cause__ or exc.__context__})") from exc
    if not mx.metal.is_available():
        raise AnalysisError("UMAP 需要 Metal GPU")
    mx.set_default_device(mx.gpu)
    mx.set_memory_limit(4500 * 2**20)
    mx.set_cache_limit(320 * 2**20)
    model = UMAP(n_components=2, n_neighbors=neighbors, n_epochs=epochs, min_dist=min_dist, random_state=seed,
                 spread=spread, learning_rate=learning_rate, negative_sample_rate=negative_sample_rate)
    mx.synchronize()
    start = perf_counter()
    try:
        # mlx-vis reports epoch 0 after initialization, then completed epochs.
        # Never retain or send the coordinate snapshots.
        callback = (lambda epoch, _: progress("umapEpochs", epoch, epochs)) if progress else None
        xy = np.asarray(model.fit_transform(values, epoch_callback=callback), dtype="<f4")
        mx.synchronize()
        elapsed = perf_counter() - start
        if xy.shape != (len(values), 2) or not np.isfinite(xy).all() or not np.ptp(xy, axis=0).all():
            raise AnalysisError("UMAP 坐标无效")
        return xy, elapsed
    finally:
        mx.clear_cache()


def fit(session, options, *, progress=None):
    if progress:
        progress("sample")
    keys, available = select_rows(session, options)
    if len(keys) < 32:
        raise AnalysisError("UMAP 至少需要 32 个事件")
    features = options["features"]
    if len(set(features)) != len(features) or len(features) < 2:
        raise AnalysisError("UMAP 至少需要两个不同通道")
    neighbors = integer(options.get("neighbors",15), 2, min(200,len(keys)-1), "n_neighbors")
    epochs = integer(options.get("epochs",200), 10, 2000, "UMAP epochs")
    seed = options.get("seed", SEED)
    minimum = options.get("minDist",.1)
    spread = options.get("spread",1.)
    rate = options.get("learningRate",1.)
    negatives = integer(options.get("negativeSampleRate",5),1,50,"negative_sample_rate")
    normalize = options.get("standardize", True)
    if (any(type(p) not in (float,int) or not np.isfinite(p) for p in (minimum,spread,rate))
            or not 0 <= minimum <= spread or spread <= 0 or rate <= 0 or type(normalize) is not bool):
        raise AnalysisError("请检查最小距离、分布范围与学习率")
    transform = options.get("transform","logicle")
    values = gather(session, keys, features, transform=transform, progress=progress)
    if progress:
        progress("scale")
    mean, std = values.mean(axis=0, dtype=np.float64), values.std(axis=0, dtype=np.float64)
    if np.count_nonzero(std) < 2:
        raise AnalysisError("UMAP 至少需要两个有变化的通道")
    if normalize:
        values -= mean
        values /= np.where(std > 0, std, 1)
    # Keep third-party diagnostics off the JSON line protocol.
    if progress:
        progress("umapInit")
    with redirect_stdout(sys.stderr):
        xy, seconds = embed(values, neighbors=neighbors, epochs=epochs, min_dist=minimum, seed=seed,
                            spread=spread, learning_rate=rate, negative_sample_rate=negatives,
                            **({"progress": progress} if progress else {}))
    if progress:
        progress("write")
    xy.tofile(session.directory / "umap.f32")
    keys.tofile(session.directory / "keys.u32")
    return dict(count=len(keys), available=available, seconds=seconds, seed=seed, neighbors=neighbors,
                epochs=epochs, minDist=minimum, preprocessing=transform+"-signals-linear-other-"+("zscore" if normalize else "unscaled")+"-v1")


def color_scale(session, name, low, high, pad):
    """Report channel units at equally spaced positions in the linked color column."""
    from .desktop import transform_axis
    channel = next(c for c in session.panel.samples[0].channels if c.detector == name)
    scale = "logicle" if channel.role == "signal" else "linear"
    ticks = np.linspace(low, high, 5 if high > low else 1)
    values = transform_axis(ticks, scale, inverse=True)
    if scale == "logicle":
        # A zero stored in the Float32 display column inverts to a tiny offset.
        zero = transform_axis(np.zeros(1), scale).astype("<f4")[0]
        values[ticks == float(zero)] = 0
    return dict(channel=name, scale=scale, values=values.tolist(), inset=pad/(high-low+2*pad))


def link(session, project, options):
    keys = np.fromfile(session.directory / "keys.u32", dtype="<u4").reshape(-1, 2)
    # A gate projection links only the current tube. A joint map can
    # reference other masks and must resolve all deferred edits first.
    single = np.all(keys[:, 0] == project["selected"])
    session.evaluate(project, deferred=set() if single else None)
    names = [project["x"], project["y"], options.get("color") or project["x"]]
    data = gather(session, keys, names, project["focus"])
    # Common limits across tubes. Switching the active tube never changes the view.
    axes = []
    legend = None
    for i, col in enumerate(data[:, :3].T):
        low, high = float(col.min()), float(col.max())
        pad = (high-low)*.035 if high > low else 1.
        if i == 2 and options.get("color"):
            legend = color_scale(session, names[2], low, high, pad)
        col -= low-pad
        col /= high-low+2*pad
        axes.append([low-pad, high+pad])
    data.tofile(session.directory / "linked.f32")
    return dict(limits=axes[:2], colorScale=legend)

"""Offline UMAP fits and source-row lookup. Load the JIT stack only on a fit."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext, redirect_stdout
from functools import lru_cache
import sys
from time import perf_counter
from typing import NamedTuple

import numpy as np

from .cache import ColumnCache, Masks, config_key, worker_budget
from .fcs import AnalysisError, ColumnMatrix
from .gates import gate_column

SEED = 42
UMAP_VERSION = "0.6.1"
UMAP_BACKEND = f"umap-learn-{UMAP_VERSION}-adam-v1"
DEFAULT_LEARNING_RATE = 1.0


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
        masks = session.masks[index]
        if isinstance(masks, Masks) and masks.records[parent].count == masks.n:
            # Sampling range(n) uses the same RNG draws as sampling arange(n).
            row = (np.sort(rng.choice(masks.n, count, replace=False)) if count < masks.n
                   else np.arange(count, dtype="<u4"))
        else:
            row = np.flatnonzero(masks[parent])
            if count < len(row):
                row = np.sort(rng.choice(row, count, replace=False))
        keys[start:start+count, 0] = index
        keys[start:start+count, 1] = row
        start += count
    return keys, available


class RowBlock(NamedTuple):
    slot: int
    size: int
    start: int
    stop: int
    rows: np.ndarray | slice


def row_blocks(session, keys):
    """Validate each tube once and resolve original IDs to loaded sample slots."""
    if (not len(keys) or keys[0, 0] < 0 or keys[-1, 0] >= len(session.masks)
            or np.any(keys[1:, 0] < keys[:-1, 0])):
        raise AnalysisError("UMAP 样本索引无效")
    boundaries = np.r_[0, np.flatnonzero(keys[1:, 0] != keys[:-1, 0]) + 1, len(keys)]
    for lo, hi in zip(boundaries, boundaries[1:]):
        i = int(keys[lo, 0])
        mask = session.masks[i]
        if mask is None:
            raise AnalysisError("UMAP 样本索引无效")
        slot = session.slots[i] if getattr(session, "slots", None) is not None else i
        size = mask.n if isinstance(mask, Masks) else len(mask["All"])
        rows = keys[lo:hi, 1]
        if rows[0] < 0 or rows[-1] >= size or np.any(rows[1:] <= rows[:-1]):
            raise AnalysisError("UMAP 事件索引无效")
        # Only after checking strict order can a contiguous run use a view.
        if int(rows[-1]) - int(rows[0]) + 1 == len(rows):
            rows = slice(int(rows[0]), int(rows[-1]) + 1)
        yield RowBlock(slot, size, lo, hi, rows)


def read_column(session, block, name, scale):
    """Read an aligned column or a subset. Callers must not mutate this view."""
    i, size, lo, hi, rows = block
    # Batch reads on lazy matrices must not evict the user's last viewed axes
    # from either cache, even when a block spans an entire tube.
    if isinstance(session.columns, ColumnCache) and (
            hi - lo < .75 * size or isinstance(session.prepared[i].corrected, ColumnMatrix)):
        subset = session.columns.subset(i, name, scale, rows)
        if subset is None:
            from .desktop import scale_rule
            subset = gate_column(session.prepared[i], name, scale_rule(scale), rows=rows)
        return subset[0]
    return session.columns(i, name, scale)[0][rows]


def gather(session, keys, names, gate=None, transform="logicle", *, dtype="<f4", progress=None,
           executor=None):
    """Aligned columns at immutable (sample index, original row) pairs."""
    if transform not in ("logicle", "asinh", "wide", "linear"):
        raise AnalysisError("Invalid signal transform")
    scales = {c.detector: transform if c.role == "signal" else "linear"
              for c in session.panel.samples[0].channels}
    if not set(names) <= scales.keys():
        raise AnalysisError("UMAP 通道或门无效")
    blocks = list(row_blocks(session, keys))
    values = np.empty((len(keys), len(names) + int(gate is not None)), dtype=dtype)
    if progress:
        progress("features", 0, len(blocks) * len(names))
    destinations = {}
    for j, name in enumerate(names):
        destinations.setdefault(name, []).append(j)
    jobs = []
    for block in blocks:
        if gate is not None:
            mask = session.masks[keys[block.start, 0]]
            if gate not in mask:
                raise AnalysisError("UMAP 通道或门无效")
            values[block.start:block.stop, -1] = mask[gate][block.rows]
        jobs.extend((block, name) for name in destinations)

    def fill(job):
        block, name = job
        col = read_column(session, block, name, scales[name])
        for j in destinations[name]:
            values[block.start:block.stop, j] = col
        return len(destinations[name])

    largest = max(block.stop - block.start for block in blocks)
    workers = worker_budget(largest, len(jobs), transforms=True)
    parallel = workers > 1 and largest >= 4096 and transform in ("logicle", "wide")
    if parallel and len(blocks) > 1 and largest <= 32768:
        # Sparse training samples often touch cold, independent tube files.
        # Spread the first reads across tubes instead of queueing every marker
        # for a single file. Each job owns the same output slice as before.
        jobs = [(block, name) for name in destinations for block in blocks]
    # Streaming assignment can reuse one bounded pool for every block.
    with (ThreadPoolExecutor(workers, thread_name_prefix="feature")
          if parallel and executor is None else nullcontext(executor if parallel else None)) as pool:
        done = 0
        for count in (pool.map(fill, jobs) if pool else map(fill, jobs)):
            done += count
            if progress:
                progress("features", done, len(blocks) * len(names))
    if not np.isfinite(values).all():
        raise AnalysisError("UMAP 通道具有非有限数值")
    return values


@lru_cache(maxsize=32)
def curve_parameters(spread, min_dist):
    """Fit 1/(1 + a*d**(2*b)) without taking zero to a negative power."""
    from scipy.optimize import least_squares
    # Use t = d/spread on the same 300-point grid as mlx-vis. At t=0
    # the residual is identically zero. Keep both parameters positive.
    t = np.linspace(0., 3., 300)[1:]
    target = np.exp(-np.maximum(t - min_dist / spread, 0.))

    def residual(params):
        a, b = params
        return 1. / (1. + a * t ** (2 * b)) - target

    try:
        fit = least_squares(residual, (1., 1.), bounds=(0., np.inf),
                            ftol=1e-12, xtol=1e-12, gtol=1e-12)
        unit_a, b = fit.x
        log_a = np.log(unit_a) - 2 * b * np.log(spread)
        limits = np.finfo(np.float32)
        if fit.success and b > 0 and np.log(limits.tiny) < log_a < np.log(limits.max):
            return float(np.exp(log_a)), float(b)
    except (FloatingPointError, ValueError, np.linalg.LinAlgError):
        pass
    raise AnalysisError(f"UMAP 距离曲线拟合失败，请调整分布范围或最小距离 (spread={spread}, min_dist={min_dist})")


def embed_metal_research(values, *, neighbors, epochs, min_dist, seed, spread=1., learning_rate=.1,
                         negative_sample_rate=5, progress=None):
    """Historical MLX experiment. Never selected by the desktop or CLI."""
    from . import metal_neighbors
    try:
        import mlx.core as mx
        from mlx_vis import UMAP
    except ImportError as exc:
        raise AnalysisError(f"MLX import failed: {exc} ({exc.__cause__ or exc.__context__})") from exc
    if not mx.metal.is_available():
        raise AnalysisError("UMAP 需要 Metal GPU")
    curve_parameters(spread, min_dist)  # Validate before building the neighbor graph.
    mx.set_default_device(mx.gpu)
    mx.set_memory_limit(4500 * 2**20)
    mx.set_cache_limit(320 * 2**20)
    class StableUMAP(UMAP):
        _find_ab_params = staticmethod(curve_parameters)

    model = StableUMAP(n_components=2, n_neighbors=neighbors, n_epochs=epochs, min_dist=min_dist, random_state=seed,
                 spread=spread, learning_rate=learning_rate, negative_sample_rate=negative_sample_rate)
    mx.synchronize()
    start = perf_counter()
    try:
        # mlx-vis reports epoch 0 after initialization, then completed epochs.
        # Never retain or send the coordinate snapshots.
        callback = (lambda epoch, _: progress("umapEpochs", epoch, epochs)) if progress else None
        graph = None
        if metal_neighbors.supported(values.shape, neighbors):
            try:
                graph = metal_neighbors.search(values, neighbors, seed)
            except (RuntimeError, ValueError) as exc:
                print(f"Metal neighbor search unavailable, using mlx-vis: {exc}", file=sys.stderr)
        if graph is None:
            xy = np.asarray(model.fit_transform(values, epoch_callback=callback), dtype="<f4")
        else:
            xy = metal_neighbors.layout(model, graph, callback)
        mx.synchronize()
        elapsed = perf_counter() - start
        if xy.shape != (len(values), 2) or not np.isfinite(xy).all() or not np.ptp(xy, axis=0).all():
            raise AnalysisError("UMAP 坐标无效")
        return xy, elapsed
    finally:
        mx.clear_cache()


def umap_jobs():
    import numba
    return min(10, numba.config.NUMBA_NUM_THREADS)


def embed(values, *, neighbors, epochs, min_dist, seed, spread=1., learning_rate=DEFAULT_LEARNING_RATE,
          negative_sample_rate=5, progress=None):
    """Use the official fit end to end, including its distance curve and graph."""
    try:
        import umap
        jobs = umap_jobs()
    except Exception as exc:
        raise AnalysisError(f"无法加载 umap-learn {UMAP_VERSION}: {exc}") from exc
    if umap.__version__ != UMAP_VERSION:
        raise AnalysisError(f"需要 umap-learn {UMAP_VERSION}，当前版本为 {umap.__version__}")

    # The reference environment has no optional RINND. Specify the native
    # PyNNDescent path so an extra installation cannot change seeded fits.
    # UMAP itself uses exact distances below its small-data threshold.
    model = umap.UMAP(
        n_components=2, metric="euclidean", low_memory=True, n_jobs=jobs,
        nearest_neighbor_backend="pynndescent", compatibility_layout=False,
        init="recursive", optimizer="adam", random_state=seed, n_neighbors=neighbors,
        n_epochs=epochs, min_dist=min_dist, spread=spread, learning_rate=learning_rate,
        negative_sample_rate=negative_sample_rate,
    )
    if progress:
        progress("umapFit")
    start = perf_counter()
    try:
        xy = np.asarray(model.fit_transform(values), dtype="<f4")
    except Exception as exc:
        raise AnalysisError(f"umap-learn {UMAP_VERSION} 拟合失败: {exc or type(exc).__name__}") from exc
    elapsed = perf_counter() - start
    if (model._compatibility_layout or model._init != "recursive"
            or model._optimizer != "adam" or model.n_jobs != jobs):
        raise AnalysisError("umap-learn 实际配置与请求不一致")
    if xy.shape != (len(values), 2) or not np.isfinite(xy).all() or not np.ptp(xy, axis=0).all():
        raise AnalysisError("UMAP 坐标无效")
    return xy, elapsed


def _input_key(session, options):
    indices, parent = options["indices"], options["parent"]
    if any(parent not in session.masks[i] for i in indices):
        raise AnalysisError("样本或父门无效")
    tokens = tuple(session.masks[i].records[parent].token for i in indices)
    return tokens, config_key({k:options.get(k) for k in
        ("indices", "parent", "limit", "perTube", "tubeLimits", "seed", "features", "transform", "standardize")})


class JointPreview:
    """Copy only the upcoming map's rows from unstandardized clustering blocks."""
    @classmethod
    def prepare(cls, session, cluster, fit, cache):
        from .cache import ram
        if (fit["indices"] != cluster["indices"] or fit["parent"] != cluster["parent"]
                or fit.get("transform", "logicle") != cluster.get("transform", "logicle")
                or not set(fit["features"]) <= set(cluster["features"])):
            return None
        key = _input_key(session, fit)
        if cache.get("key") == key:
            return None
        budget = min(32 << 20, ram() // 512)
        available = sum(session.masks[i].records[fit["parent"]].count for i in fit["indices"])
        # Bound the preview before allocating row keys, including custom per-tube quotas.
        if fit.get("tubeLimits") is not None:
            limit = sum(fit["tubeLimits"])
        elif fit.get("perTube"):
            limit = fit["perTube"] * len(fit["indices"])
        else:
            limit = fit["limit"] or available
        if min(limit, available) * (8 + 4 * len(fit["features"])) > budget:
            return None
        keys, total = select_rows(session, fit)
        cols = [cluster["features"].index(name) for name in fit["features"]]
        return cls(key, keys, total, cols) if len(keys) >= 32 else None

    def __init__(self, key, keys, total, cols):
        self.key, self.keys, self.total = key, keys, total
        self.values = np.empty((len(keys), len(cols)), dtype="<f4")
        self.cols = np.asarray(cols)
        self.filled = 0

    def collect(self, block, values):
        # Full-parent training supplies all tubes at once. Streaming supplies
        # one tube per block, in order, with at most one producer.
        start = 0
        while start < len(block) and self.filled < len(self.keys):
            tube = block[start, 0]
            stop = len(block) if block[-1, 0] == tube else block[:, 0].searchsorted(tube, "right")
            rows = block[start:stop, 1]
            lo = self.filled
            if self.keys[lo, 0] == tube:
                end = self.keys[:, 0].searchsorted(tube, "right")
                wanted = self.keys[lo:end, 1]
                count = wanted.searchsorted(rows[-1], "right")
                if count:
                    positions = rows.searchsorted(wanted[:count])
                    if not np.array_equal(rows[positions], wanted[:count]):
                        return
                    # Limit the size of the temporary advanced-indexing result.
                    for i in range(0, count, 8192):
                        part = positions[i:i + 8192]
                        self.values[lo+i:lo+i+len(part)] = values[np.ix_(part + start, self.cols)]
                    self.filled += count
            start = stop

    def publish(self, cache):
        if self.filled == len(self.keys):
            cache.clear()
            cache.update(key=self.key, pending=(self.keys, self.total, self.values))


def fit(session, options, *, progress=None, cache=None):
    if progress:
        progress("sample")
    # Snapshot identity includes compensation, cleaning and the entire parent
    # path. Keep only one bounded matrix, never a fitted graph or coordinates.
    cache_key = None
    if cache is not None:
        cache_key = _input_key(session, options)
        if cache.get("key") != cache_key:
            cache.clear()
    pending = cache.pop("pending", None) if cache else None
    if pending is not None:
        cache.clear()
        keys, available, values = pending
    elif cache:
        keys, available, values = cache["data"]
    else:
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
    rate = options.get("learningRate", DEFAULT_LEARNING_RATE)
    negatives = integer(options.get("negativeSampleRate",5),1,50,"negative_sample_rate")
    normalize = options.get("standardize", True)
    if (any(type(p) not in (float,int) or not np.isfinite(p) for p in (minimum,spread,rate))
            or not 0 <= minimum <= spread or spread <= 0 or rate <= 0 or type(normalize) is not bool):
        raise AnalysisError("请检查最小距离、分布范围与学习率")
    transform = options.get("transform","logicle")
    if not cache:
        if pending is None:
            values = gather(session, keys, features, transform=transform, progress=progress)
        if progress:
            progress("scale")
        mean, std = values.mean(axis=0, dtype=np.float64), values.std(axis=0, dtype=np.float64)
        if np.count_nonzero(std) < 2:
            raise AnalysisError("UMAP 至少需要两个有变化的通道")
        if normalize:
            values -= mean
            values /= np.where(std > 0, std, 1)
        if cache is not None and keys.nbytes + values.nbytes <= 128 << 20:
            values.setflags(write=False)
            cache.update(key=cache_key, data=(keys, available, values))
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
                backend=UMAP_BACKEND, nJobs=umap_jobs(), optimizer="adam", init="recursive",
                metric="euclidean", compatibilityLayout=False, spread=spread, learningRate=rate,
                negativeSampleRate=negatives, epochs=epochs, minDist=minimum,
                preprocessing=transform+"-signals-linear-other-"+("zscore" if normalize else "unscaled")+"-v1")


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
    if session.training_scope is not None or (session.key is None and project["fingerprints"]):
        indices, parent, hashes = session.training_scope or ((), None, None)
        # Linking the initial X/Y axes needs All, already in every parent path.
        # Retain that path for subsequent fits with different UMAP parameters.
        if (hashes != tuple(project["fingerprints"]) or project["focus"] not in ("All", parent)
                or not np.isin(keys[:, 0], indices).all()):
            indices, parent = np.unique(keys[:, 0]).tolist(), project["focus"]
        session = session.analysis_view(project, indices, parent, linking=True)
    else:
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

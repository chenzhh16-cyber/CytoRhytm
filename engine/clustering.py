"""High-dimensional grouping. The host owns identity, sampling, transforms and exports."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, nullcontext
from dataclasses import dataclass
from functools import partial
from threading import local
from typing import Callable, Protocol

import mmap

import numpy as np
from scipy.cluster.hierarchy import cut_tree, linkage
from scipy.cluster.vq import ClusterError, kmeans2, vq
from scipy.spatial.distance import cdist

from .analysis import _transform
from .fcs import AnalysisError, ColumnMatrix, backing_store, mapped_array
from . import marker_ranks, som
from .som import accumulate
from .consensus import consensus, RRandom
from .cache import ColumnCache, ram, worker_budget
from .reduction import SEED, gather, integer, read_column, row_blocks, select_rows


@dataclass(frozen=True)
class ClusterInput:
    keys: np.ndarray           # (tube, original row), in the same order as values
    values: np.ndarray         # training pool, or a standalone in-memory data set
    train: np.ndarray          # row positions used to fit
    features: tuple
    k: int
    epochs: int
    seed: int
    side: int
    progress: Callable | None = None
    fit_only: bool = False
    meta_mode: str = "standard"


@dataclass
class Partition:
    labels: np.ndarray | None
    codes: np.ndarray
    nodes: np.ndarray | None = None
    groups: np.ndarray | None = None
    distances: np.ndarray | None = None
    backend: str | None = None


class ClusterMethod(Protocol):
    """Internal extension point. No dynamic imports or third-party execution."""
    def __call__(self, data: ClusterInput) -> Partition: ...


BLOCK = 100_000
ASYNC_WRITE_ROWS = 1_000_000


def nearest(values, codes, *, return_distances=True, standard=False):
    """Shared by standalone fits, streaming assignment and stability runs."""
    if len(values) >= som.METAL_MIN_ROWS:
        mx = som.metal()
        if mx is not None:
            try:
                return _nearest_metal(mx, values, codes, return_distances=return_distances, standard=standard)
            except som.METAL_ERRORS:
                # Discard partial blocks, including on a failed device sync.
                pass
    return _nearest_cpu(values, codes, return_distances=return_distances, standard=standard)


def _resolve(values, codes, idx, close, distances, standard):
    if standard and som.resolve_standard(values, codes, idx, close, distances):
        return
    # Even label-only runs must recheck ambiguous rows in prototype order.
    # Bound the SciPy matrix for degenerate panels with many duplicate codes.
    batch = max(1, (8 << 20) // (8 * (len(codes) + codes.shape[1])))
    for start in range(0, len(close), batch):
        rows = close[start:start+batch]
        ambiguous = np.asarray(values[rows], dtype=np.float64)
        idx[rows] = cdist(ambiguous, codes, "sqeuclidean").argmin(1)
        del ambiguous
    if distances is None:
        return
    # Keep NumPy's exact double reduction order. Gather into a small private
    # buffer and subtract in place, widening float32 Metal inputs on demand.
    batch = max(1, (1 << 20) // (8 * codes.shape[1]))
    for start in range(0, len(idx), batch):
        sl = slice(start, start+batch)
        delta = codes[idx[sl]]
        np.subtract(values[sl], delta, out=delta, dtype=np.float64)
        np.einsum("ij,ij->i", delta, delta, out=distances[sl])
        del delta
    np.sqrt(distances, out=distances)


def _nearest_metal(mx, values, codes, *, return_distances=True, standard=False):
    c = np.asarray(codes, dtype=np.float64)
    nodes = np.empty(len(values), dtype=np.int32)
    distances = np.empty(len(values), dtype=np.float64) if return_distances else None
    for sl, ids, _, _ in som.metal_blocks(mx, values, c):
        idx = nodes[sl]
        idx[:] = ids
        _resolve(np.asarray(values[sl]), c, idx, np.flatnonzero(idx < 0),
                 distances[sl] if return_distances else None, standard)
    return nodes, distances


def _nearest_cpu(values, codes, *, return_distances=True, standard=False):
    """BLAS candidate search, with direct differences for close calls and distances."""
    c = np.asarray(codes, dtype=np.float64)
    norms = np.einsum("ij,ij->i", c, c)
    # Bound the double precision distance matrix to 32 MiB even for a 20x20 grid.
    block = max(1, (32 << 20) // (8 * len(c)))
    nodes = np.empty(len(values), dtype=np.int32)
    distances = np.empty(len(values), dtype=np.float64) if return_distances else None
    for start in range(0, len(values), block):
        sl = slice(start, start+block)
        x = np.asarray(values[sl], dtype=np.float64)
        x2 = np.einsum("ij,ij->i", x, x)
        d2 = x @ c.T
        d2 *= -2
        d2 += norms
        d2 += x2[:, None]
        np.maximum(d2, 0, out=d2)
        idx = d2.argmin(1)
        row = np.arange(len(x))
        best = d2[row, idx]
        d2[row, idx] = np.inf
        # Cancellation near a tie can reverse the winner. Recheck only those
        # rows in original prototype order, including exact duplicates.
        tolerance = 16 * np.finfo(float).eps * x.shape[1] * (x2 + norms.max())
        close = np.flatnonzero(d2.min(1) <= best + tolerance)
        del d2
        if standard:
            idx = idx.astype(np.int32)
            x = np.asarray(values[sl])
        _resolve(x, c, idx, close, distances[sl] if return_distances else None, standard)
        nodes[sl] = idx
    return nodes, distances


def _lloyd_metal(mx, training, codes):
    # Fixed block order and double precision across partial reductions.
    sums = np.zeros(codes.shape, dtype=np.float64)
    counts = np.zeros(len(codes), dtype=np.int64)
    for sl, ids, partial_sums, partial_counts in som.metal_blocks(mx, training, codes, update=True):
        sums += partial_sums
        counts += partial_counts.astype(np.int64)
        close = np.flatnonzero(ids < 0)
        if len(close):
            rows = training[sl][close]
            labels, _ = vq(rows, codes)
            np.add.at(sums, labels, rows)
            counts += np.bincount(labels, minlength=len(codes))
    if not np.isfinite(sums).all() or counts.sum() != len(training):
        raise ValueError("Invalid Metal centroid reduction")
    if not counts.all():
        raise ClusterError("Empty cluster")
    return (sums / counts[:, None]).astype(training.dtype)


def kmeans(data):
    training = data.values[data.train]
    mx = (som.metal() if data.epochs > 1 and len(training) >= som.METAL_MIN_ROWS
          and training.dtype == np.float32 else None)
    try:
        # Keep SciPy's seeded k-means++ and first iteration on both paths.
        if data.progress:
            data.progress("kmeans", 0, data.epochs)
        batch = 1 if data.progress or mx is not None else data.epochs
        codes = data.k
        for start in range(0, data.epochs, batch):
            if start and mx is not None:
                try:
                    codes = _lloyd_metal(mx, training, codes)
                except som.METAL_ERRORS:
                    # Replay from the seed so fallback never mixes reduction
                    # orders or sends duplicate progress notifications.
                    mx = None
                    codes, _ = kmeans2(training, data.k, iter=start+1, minit="++",
                                       missing="raise", rng=data.seed)
            else:
                codes, _ = kmeans2(training, codes, iter=batch, minit="matrix" if start else "++",
                                   missing="raise", rng=data.seed)
            if data.progress:
                data.progress("kmeans", start + batch, data.epochs)
    except ClusterError as exc:
        raise AnalysisError("存在空簇，请减少聚类数") from exc
    backend = "mlx-kmeans-v1" if mx is not None else "scipy-kmeans2-v1"
    if data.fit_only:
        return Partition(None, codes, backend=backend)
    if data.progress:
        data.progress("assign")
    labels, _ = nearest(data.values, codes, return_distances=False)
    if len(np.unique(labels)) != data.k:
        raise AnalysisError("存在空簇，请减少聚类数")
    return Partition(labels, codes, backend=backend)


def _meta(data, codes):
    # Retain empty prototypes for reproducible re-cuts on the same grid.
    if data.meta_mode == "standard":
        groups = consensus(codes, data.k, data.seed, data.progress)
    elif data.meta_mode == "fast":
        if data.progress:
            data.progress("meta")
        groups = cut_tree(linkage(codes, method="average"), n_clusters=[data.k])[:, 0]
    else:
        raise AnalysisError("Invalid FlowSOM mode")
    if data.fit_only:
        return Partition(None, codes, groups=groups)
    if data.progress:
        data.progress("assign")
    nodes, distances = nearest(data.values, codes, standard=data.meta_mode == "standard")
    return Partition(groups[nodes], codes, nodes, groups, distances)


def flowsom(data):
    """Online, square-grid variant of Van Gassen et al., doi:10.1002/cyto.a.22625."""
    side = data.side
    count = side * side
    standard = data.meta_mode == "standard"
    if standard:
        rng = RRandom(data.seed)
        initial = data.train[rng.sample(len(data.train), count)]
    else:
        rng = np.random.default_rng(data.seed)
        initial = rng.choice(data.train, count, replace=False)
    codes = data.values[initial].astype(np.float64)
    grid = codes.reshape(side, side, -1)
    # Rectangles implement Chebyshev neighbourhoods without forming an NxN matrix.
    windows = []
    steps = len(data.train)*data.epochs
    schedule = None
    start = max(1, round(.6 * side))
    if standard:
        # R FlowSOM uses the 67th percentile of all Chebyshev grid
        # distances (including the diagonal) and subtracts a fixed step.
        coords = np.indices((side, side)).reshape(2, -1).T
        radius = np.quantile(cdist(coords, coords, "chebyshev"), .67)
        start = int(radius)
        schedule = np.array([radius, radius/steps, 1.0])
    for radius in range(start + 1):
        windows.append([grid[max(0,x-radius):x+radius+1, max(0,y-radius):y+radius+1]
                        for x in range(side) for y in range(side)])
    step = 0
    if data.progress:
        data.progress("som", 0, steps)
    for _ in range(data.epochs):
        # The reference applies one final update at the terminal learning
        # rate if the previous epoch's total absolute change was below 1.
        stopping = standard and schedule[2] < 1
        if standard:
            schedule[2] = 0
        else:
            order = rng.choice(data.train, len(data.train))
        for offset in range(0,len(data.train),512):
            if standard:
                size = 1 if stopping else min(512, len(data.train)-offset)
                batch = data.train[rng.rows(len(data.train), size)]
            else:
                batch = order[offset:offset+512]
            if som.advance(data.values, codes, side, batch, steps if stopping else step,
                           steps, start, schedule):
                step += len(batch)
            else:
                for i in batch:
                    if standard:
                        radius = int(schedule[0])
                        schedule[0] = max(0, schedule[0]-schedule[1])
                        rate = .05 - .04*(steps if stopping else step)/steps
                        metric = "euclidean"
                    else:
                        t = step / max(1, steps-1)
                        radius, rate, metric = int(start * (1-t)), .05-.04*t, "sqeuclidean"
                    winner = cdist(data.values[i:i+1], codes, metric).argmin()
                    patch = windows[radius][winner]
                    diff = data.values[i] - patch
                    if standard and schedule[2] < 1:
                        schedule[2] += np.abs(diff).sum()
                    patch += rate * diff
                    step += 1
            if data.progress:
                data.progress("som", step, steps)
            if stopping:
                return _meta(data, codes)
    return _meta(data, codes)


METHODS: dict[str, ClusterMethod] = {"kmeans": kmeans, "flowsom": flowsom}


def _ari(counts):
    table = counts.astype(float)
    def pairs(n):
        return (n*(n-1)).sum()/2
    x, y = pairs(table.sum(0)), pairs(table.sum(1))
    expected = x*y/pairs(table.sum())
    span = (x+y)/2-expected
    return float((pairs(table)-expected)/span) if span else 1.


def _tree(codes):
    """Prim's algorithm, including coincident prototypes (zero-length edges)."""
    distances = cdist(codes, codes)
    seen = np.zeros(len(codes), bool)
    best = np.full(len(codes), np.inf)
    parent = np.zeros(len(codes), int)
    edges = []
    j = 0
    for _ in range(len(codes)-1):
        seen[j] = True
        changed = distances[j] < best
        parent[changed] = j
        best[changed] = distances[j, changed]
        j = int(np.argmin(np.where(seen, np.inf, best)))
        edges.append([int(parent[j]), j])
    return edges


def _scratch_column(n, dtype):
    # Above 128 MiB allow the OS to reclaim dirty pages without anonymous swap.
    size = n * np.dtype(dtype).itemsize
    store = backing_store(size) if size > 128 << 20 else None
    if store is None:
        return np.empty(n, dtype=dtype)
    with store:
        store.truncate(size)
        return mapped_array(store, (n,), access=mmap.ACCESS_WRITE, dtype=dtype)


def _unscaled_columns(session, slots, name):
    # Never use the original FCS in place of a software-corrected matrix.
    # Every contributing tube must agree that widening involves no arithmetic.
    if not isinstance(session.columns, ColumnCache):
        return None
    columns = {}
    for slot in slots:
        prepared = session.prepared[slot]
        if not isinstance(prepared.corrected, ColumnMatrix):
            return None
        column = prepared.corrected.unscaled_column(prepared.sample.detectors.index(name))
        if column is None:
            return None
        columns[slot] = column
    return columns


def _prepare_marker_views(session, n, markers):
    # Ordinary imports, one-axis statistics and small selections keep the
    # input layout. Multiple full marker scans benefit from consecutive reads.
    return (ram() <= 8 << 30 and n >= 100_000 and len(markers) >= 6
            and isinstance(session.columns, ColumnCache))


def _phenotypes(session, keys, labels, markers, k, transform=None, progress=None):
    """Select exact marker ranks together when possible. Scales are monotone, so
    transform the bracketing order statistics BEFORE interpolation. This also
    preserves the distinct float64 linear and float32 display median rules.
    """
    from .desktop import scale_rule
    # A manual merge may collapse every group. Fitting still requires K >= 2.
    integer(k, 1, 64, "K")
    if (not len(keys) or len(labels) != len(keys) or labels.min() < 0 or labels.max() >= k
            or not markers or len(set(markers)) != len(markers)
            or transform not in (None, "logicle", "wide", "linear", "asinh")):
        raise AnalysisError("Invalid phenotype data")
    multi = marker_ranks.eligible(session, len(keys), markers)
    if progress:
        progress("medians", 0, len(markers) + (3 if multi else 0))
    channels = session.panel.samples[0].channels
    if not set(markers) <= {c.detector for c in channels}:
        raise AnalysisError("UMAP 通道或门无效")
    signals = {c.detector for c in channels if c.role == "signal"}
    # bincount widens uint8 assignments to platform integers. Bound that
    # temporary to a block rather than allocating 8 bytes per parent event.
    counts = np.zeros(k, dtype=np.int64)
    for start in range(0, len(labels), BLOCK):
        counts += np.bincount(labels[start:start+BLOCK], minlength=k)
    offsets = np.r_[0, counts.cumsum()]
    members = [slice(lo, hi) for lo, hi in zip(offsets, offsets[1:])]
    blocks = []
    for start in range(0, len(keys), BLOCK):
        if start and tuple(keys[start-1]) >= tuple(keys[start]):
            raise AnalysisError("UMAP 事件索引无效")
        for block in row_blocks(session, keys[start:start+BLOCK]):
            blocks.append((block, start + block.start))

    selected = {}
    ranks = np.array([.01, .99]) * (len(keys)-1)
    bounds = np.column_stack((np.floor(ranks), np.ceil(ranks))).astype(np.intp)
    if multi:
        try:
            selected = marker_ranks.select(session, blocks, labels, markers, counts,
                                           bounds if transform is not None else None, progress)
        except MemoryError:
            pass  # The original single-column implementation needs less scratch.
    if len(selected) < len(markers):
        # Only scalar columns need an event-sized scatter index.
        index_type = np.uint32 if len(keys) < 2**32 else np.intp
        destination = np.empty(len(keys), dtype=index_type)
        for start in range(0, len(keys), BLOCK):
            part = labels[start:start+BLOCK]
            for j in np.flatnonzero(np.bincount(part, minlength=k)):
                indices = np.flatnonzero(part == j)
                destination[start + indices] = np.arange(offsets[j], offsets[j]+len(indices), dtype=index_type)
                offsets[j] += len(indices)
        blocks = [(block, destination[lo:lo+block.stop-block.start]) for block, lo in blocks]

    medians = [[] for _ in members]
    heat = [[] for _ in members]
    active = [j for j, sl in enumerate(members) if sl.start != sl.stop]
    scratch = local()
    slots = {block.slot for block, _ in blocks}
    # Saved assignments can reach this point without running cluster().
    if not selected and _prepare_marker_views(session, len(keys), markers):
        for slot in slots:
            matrix = session.prepared[slot].corrected
            if isinstance(matrix, ColumnMatrix):
                matrix.prepare_markers()
    sources = {name: _unscaled_columns(session, slots, name) for name in markers if name not in selected}

    def compute(name):
        if name in selected:
            column = selected[name]
            return summarize(name, column[active], column[k:])
        columns = sources[name]
        dtype = np.float32 if columns is not None else np.float64
        if not hasattr(scratch, "column") or scratch.column.dtype != dtype:
            scratch.column = None
            scratch.column = _scratch_column(len(keys), dtype)
        raw = scratch.column
        for block, dest in blocks:
            if columns is not None:
                # The immutable DATA snapshot was checked for finiteness on read.
                values = columns[block.slot][block.rows]
            else:
                values = read_column(session, block, name, "linear")
                if not np.isfinite(values).all():
                    raise AnalysisError("Nonfinite marker data")
            raw[dest] = values
        pairs = []
        for j in active:
            values = raw[members[j]]
            mid = [(len(values)-1)//2, len(values)//2]
            values.partition(mid)
            pairs.append(values[mid])
        if transform is not None:
            raw.partition(bounds.ravel())
        return summarize(name, pairs, raw[bounds] if transform is not None else None)

    def summarize(name, pairs, tails):
        # Only the order selection can operate on original float32 values.
        # Widen both middle values BEFORE averaging or applying transforms.
        pairs = np.asarray(pairs, dtype=np.float64)
        linear = pairs.mean(axis=1)
        if transform is None:
            return linear, None
        anchors = np.vstack((tails, pairs))
        if name in signals and transform != "linear":
            anchors = _transform(anchors.ravel(), scale_rule(transform)).reshape(-1, 2)
        anchors = anchors.astype(np.float32)
        if not np.isfinite(anchors).all():
            raise AnalysisError("Nonfinite marker data")
        # Match NumPy's linear quantile interpolation from the nearer end.
        a, b = anchors[:2].T
        t = ranks - bounds[:, 0]
        low, high = np.where(t < .5, a + (b-a)*t, b - (b-a)*(1-t))
        width = high-low if high > low else 1.
        display = anchors[2:].mean(axis=1).astype(float)
        return linear, np.clip((display-low)/width, 0, 1)

    # Two sequential column scans can overlap on a large, transposed panel.
    # Keep both scratch buffers within 1/32 of RAM, at most 256 MiB total.
    workers = worker_budget(len(keys), len(markers))
    contiguous = all(cols and all(col.flags.c_contiguous for col in cols.values())
                     for cols in sources.values())
    if contiguous:
        workers = max(workers, worker_budget(1, min(2, len(markers))))
    budget = min(256 << 20, ram() // 32)
    width = 4 if contiguous else 8
    workers = min(workers, max(1, budget // (width * len(keys))))
    parallel = bool(sources) and workers > 1 and len(keys) >= 50_000
    with (ThreadPoolExecutor(workers, thread_name_prefix="median") if parallel else nullcontext()) as pool:
        results = pool.map(compute, markers) if pool else map(compute, markers)
        for column, (linear, display) in enumerate(results, 1):
            for i, j in enumerate(active):
                medians[j].append(float(linear[i]))
                if display is not None:
                    heat[j].append(float(display[i]))
            if progress:
                passes = 3 if selected else 0
                progress("medians", passes + column, passes + len(markers))
    return medians, heat


def marker_medians(session, keys, labels, markers, k, *, progress=None):
    return _phenotypes(session, keys, labels, markers, k, progress=progress)[0]


def marker_percentiles(session, keys, labels, markers, k, transform):
    return _phenotypes(session, keys, labels, markers, k, transform)[1]


def saved_medians(session, opts, *, include_heat=False):
    """Recover medians for older projects without refitting or using today's parent mask."""
    data = np.fromfile(session.directory/"assignments.u32", dtype="<u4").reshape(-1, 3)
    if not np.isin(data[:, 0], opts["indices"]).all():
        raise AnalysisError("Invalid phenotype samples")
    args = (session, data[:, :2], data[:, 2], opts.get("markers", opts["features"]), opts["k"])
    medians, heat = _phenotypes(*args, opts.get("transform", "logicle") if include_heat else None)
    result = dict(markerMedians=medians)
    if include_heat:
        result["heat"] = heat
    return result


def _scale(x, offset, scale):
    x -= offset
    x /= scale
    if not np.isfinite(x).all():
        raise AnalysisError("Nonfinite scaled data")


def cluster(session, opts, *, progress=None, upcoming=None):
    features = opts["features"]
    method = opts.get("algorithm", "kmeans")
    som = method == "flowsom"
    mode = opts.get("metaMode", "standard")
    if som and mode not in ("standard", "fast"):
        raise AnalysisError("Invalid FlowSOM mode")
    if method not in METHODS or len(features) < 2:
        raise AnalysisError("聚类需要有效的方法和至少两个通道")
    side = integer(opts.get("side",10), 2, 20, "SOM grid")
    k = integer(opts["k"], 2, min(side*side,64) if som else 32, "K")
    epochs = integer(opts.get("epochs",10 if som else 30), 1, 300, "Iterations")
    seed = integer(opts.get("seed",SEED),0,2**31-1,"Seed")
    transform = opts.get("transform","logicle")
    standardize = opts.get("standardize",True)
    profile = opts.get("markers", features)
    if (type(standardize) is not bool or len(set(features)) != len(features) or len(set(profile)) != len(profile)
            or not set(features) <= set(profile) <= set(session.panel.detectors)):
        raise AnalysisError("分析通道无效")
    if progress:
        progress("sample")
    cache = getattr(session, "cluster_cache", None) if hasattr(session, "slots") else None
    if cache is not None:
        identity = tuple((i, session.masks[i].records[opts["parent"]].token) for i in opts["indices"])
        inputs = identity, tuple(features), transform, standardize
        if cache.get("inputs") != inputs:
            cache.clear()
    source = opts.get("prototype")
    if source is None:
        if opts.get("sourceID"):
            raise AnalysisError("Missing SOM model")
        fit_keys, n = select_rows(session, dict(opts, limit=opts.get("limit", 0)))
        if not n:
            raise AnalysisError("父门内没有事件")
        training = len(fit_keys)
        if training < (side*side if som else k):
            raise AnalysisError("Training N is smaller than the grid or K")
        # Full-parent training has deterministic row order even when the seed
        # changes. A matrix scaled on a smaller training sample is not equivalent.
        if training == n and cache and cache.get("full_fit") and cache["values"] is not None:
            pool = cache["values"]
            offset, scale = cache["full_fit"]
        else:
            pool = gather(session, fit_keys, features, transform=transform, progress=progress)
            if upcoming is not None and training == n:
                upcoming.collect(fit_keys, pool)
            if progress:
                progress("scale")
            sd = pool.std(axis=0,dtype=float)
            if np.count_nonzero(sd) < 2:
                raise AnalysisError("聚类至少需要两个有变化的通道")
            offset = pool.mean(axis=0,dtype=float) if standardize else np.zeros(len(features))
            scale = np.where(sd>0,sd,1) if standardize else np.ones(len(features))
            _scale(pool, offset, scale)
    else:
        if (not som or source["features"] != features or source["transform"] != transform
                or source["standardize"] != standardize or source["side"] != side):
            raise AnalysisError("Reference SOM feature mismatch")
        offset, scale, codes = (np.asarray(source[s],dtype=float) for s in ("offset","scale","codes"))
        training = source["training"]
        if (offset.shape != (len(features),) or scale.shape != offset.shape or np.any(scale<=0)
                or codes.shape != (side*side,len(features))
                or not all(np.isfinite(v).all() for v in (offset,scale,codes))):
            raise AnalysisError("Invalid SOM model")
        fit_keys = pool = None
    runs = 3 if opts.get("stability") and source is None else 1
    parts = []
    train = np.arange(training) if pool is not None else np.empty(0, int)
    for i in range(runs):
        callback = partial(progress, run=i+1, runs=runs) if progress and runs > 1 else progress
        data = ClusterInput(fit_keys, pool, train, tuple(features), k, epochs, seed+i, side, callback, fit_only=True, meta_mode=mode)
        part = _meta(data, codes) if source is not None else METHODS[method](data)
        if not np.isfinite(part.codes).all():
            raise AnalysisError("Invalid cluster assignments")
        parts.append(part)
    del data, train
    if fit_keys is not None and training == n:
        keys = fit_keys
    else:
        pool = fit_keys = None
        keys, n = select_rows(session, dict(opts, limit=0, perTube=0, tubeLimits=None))
        if not n:
            raise AnalysisError("父门内没有事件")
    part = parts[0]
    # Reuse only complete, ordered parent matrices from the desktop training
    # session. A new mask, compensation or permutation invalidates the match.
    cached_nodes = cached_distances = retained = None
    reuse_nodes = False
    if cache is not None:
        matrix_key = offset.tobytes(), scale.tobytes()
        if cache.get("key") != matrix_key:
            cache.clear()
        budget = min(384 << 20, ram() // 40)
        code_key = part.codes.tobytes() if som else None
        if som and n * 6 <= budget:
            budget -= n * 6
            if cache.get("codes") == code_key and cache.get("nodes") is not None:
                cached_nodes, cached_distances = cache["nodes"]
                reuse_nodes = True
            else:
                cached_nodes = np.empty(n, dtype="<u2")
                cached_distances = np.empty(n, dtype="<f4")
        if n * len(features) * 4 <= budget:
            if pool is None:
                pool = cache.get("values")
            retained = pool if pool is not None else np.empty((n, len(features)), dtype="<f4")
    backend = "cytorhytm-online-som-consensus-v1" if mode == "standard" else "cytorhytm-online-som-average-v1"
    extra = dict(training=training, backend=backend if som else part.backend)
    sums = np.zeros((k, len(features)))
    counts = np.zeros(k, dtype=np.int64)
    node_counts = np.zeros(side*side, dtype=np.int64)
    tables = np.zeros((runs-1, k, k), dtype=np.int64)
    labels = np.empty(n, dtype=np.uint8)
    rows = []
    if progress:
        progress("assign", 0, n)
    with ExitStack() as stack:
        def output(name):
            return stack.enter_context((session.directory/name).open("wb"))
        assignments = output("clusters.u32")
        if som:
            nodes_file, distance_file = output("nodes.u16"), output("distance.f32")
        # Prepare just the current tube while assignment is already reading
        # those pages. Only one bounded write buffer can be live at a time.
        writer = (stack.enter_context(ThreadPoolExecutor(1, thread_name_prefix="columns"))
                  if _prepare_marker_views(session, n, profile) and not marker_ranks.eligible(session, n, profile)
                  else None)
        # While Metal assigns this block, prepare just the next one on CPU.
        # Keep I/O, progress, reductions and GPU calls in original row order.
        # The single producer never waits on its own executor.
        reader = feature_pool = sink = None
        workers = worker_budget(BLOCK, len(features), transforms=True)
        if (pool is None and n > BLOCK and workers > 1
                and BLOCK * len(features) * 4 <= min(32 << 20, ram() // 256)):
            if transform in ("wide", "logicle"):
                feature_pool = stack.enter_context(ThreadPoolExecutor(workers, thread_name_prefix="feature"))
            reader = stack.enter_context(ThreadPoolExecutor(1, thread_name_prefix="next_block"))
            if n >= ASYNC_WRITE_ROWS:
                sink = stack.enter_context(ThreadPoolExecutor(1, thread_name_prefix="assignment_io"))

        def prepare_block(block):
            x = gather(session, block, features, transform=transform, executor=feature_pool)
            if upcoming is not None:
                upcoming.collect(block, x)
            _scale(x, offset, scale)
            return x

        def write_block(block, assigned, nodes, distances):
            if som:
                nodes.astype("<u2", copy=False).tofile(nodes_file)
                distances.astype("<f4", copy=False).tofile(distance_file)
            np.column_stack((block, assigned)).astype("<u4", copy=False).tofile(assignments)

        next_read = writing = None
        boundaries = keys[:, 0].searchsorted([*opts["indices"], opts["indices"][-1]+1])
        for i, start, end in zip(opts["indices"], boundaries, boundaries[1:]):
            pending = None
            if writer and end > start:
                slot = session.slots[i] if getattr(session, "slots", None) is not None else i
                matrix = session.prepared[slot].corrected
                if isinstance(matrix, ColumnMatrix):
                    pending = writer.submit(matrix.prepare_markers)
            sizes = np.zeros(k, dtype=np.int64)
            for lo in range(start, end, BLOCK):
                hi = min(lo+BLOCK, end)
                block = keys[lo:hi]
                if pool is None:
                    x = next_read.result() if next_read is not None else prepare_block(block)
                    if reader and hi < n:
                        # Cross tube boundaries, skipping empty parents. Never
                        # combine two tubes into the same numerical block.
                        stop = end if hi < end else boundaries[boundaries.searchsorted(hi, side="right")]
                        next_read = reader.submit(prepare_block, keys[hi:min(hi+BLOCK,stop)])
                    else:
                        next_read = None
                    if retained is not None:
                        retained[lo:hi] = x
                else:
                    x = pool[lo:hi]
                if reuse_nodes:
                    nodes, distances = cached_nodes[lo:hi], cached_distances[lo:hi]
                else:
                    nodes, distances = nearest(x, part.codes, return_distances=som, standard=som and mode == "standard")
                    if cached_nodes is not None:
                        cached_nodes[lo:hi], cached_distances[lo:hi] = nodes, distances
                if som:
                    node_counts += np.bincount(nodes, minlength=side*side)
                    group = part.groups[nodes]
                else:
                    group = nodes
                if group.min() < 0 or group.max() >= k:
                    raise AnalysisError("Invalid cluster assignments")
                labels[lo:hi] = group
                sizes += np.bincount(group, minlength=k)
                if not accumulate(x, labels[lo:hi], sums):
                    # Seed each bin with its previous sum to keep event order.
                    bins = np.concatenate((np.arange(k), group))
                    for j in range(len(features)):
                        weights = np.concatenate((sums[:, j], x[:, j]))
                        sums[:, j] = np.bincount(bins, weights=weights, minlength=k)
                for table, other in zip(tables, parts[1:]):
                    ids, _ = nearest(x, other.codes, return_distances=False, standard=som and mode == "standard")
                    other_group = other.groups[ids] if som else ids
                    table += np.bincount(k*group + other_group, minlength=k*k).reshape(k, k)
                # At most one immutable result block in flight. Join before
                # reporting completion or publishing any reusable state.
                if writing is not None:
                    writing.result()
                if sink and hi < n:
                    writing = sink.submit(write_block, block, labels[lo:hi], nodes, distances)
                else:
                    write_block(block, labels[lo:hi], nodes, distances)
                if progress:
                    progress("assign", int(hi), n)
            if pending is not None:
                pending.result()
            counts += sizes
            rows.append(dict(index=i, count=int(end-start), sizes=sizes.tolist()))
    del pool, x
    if not som and (not counts.all() or not tables.sum(axis=1).all()):
        raise AnalysisError("存在空簇，请减少聚类数")
    if runs > 1:
        if progress:
            progress("agreement")
        extra["agreement"] = [_ari(table) for table in tables]
    if progress:
        progress("profiles")
    profiles = (sums / np.maximum(counts[:, None], 1)).tolist()
    if som:
        extra.update(model=dict(features=features, side=side, training=training, transform=transform,
                                standardize=standardize, codes=part.codes.tolist(),
                                offset=offset.tolist(), scale=scale.tolist()),
                     nodeGroups=part.groups.tolist(), edges=_tree(part.codes), nodeCounts=node_counts.tolist())
    extra["markerMedians"], heat = _phenotypes(session, keys, labels, profile, k, transform, progress)
    if progress:
        progress("write")
    if cache is not None:
        # Publish only after all blocks, the phenotype pass and callbacks succeed.
        full_fit = (offset, scale) if source is None and training == n else cache.get("full_fit")
        cache.update(inputs=inputs, key=matrix_key, full_fit=full_fit, values=retained, codes=code_key,
                     nodes=None if cached_nodes is None else (cached_nodes, cached_distances))
    return dict(rows=rows, profiles=profiles, cycles=[], heat=heat, **extra)

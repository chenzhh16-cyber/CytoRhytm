"""High-dimensional grouping. The host owns identity, sampling, transforms and exports."""
from dataclasses import dataclass, replace
from functools import partial
from typing import Callable, Protocol

import numpy as np
from scipy.cluster.hierarchy import cut_tree, linkage
from scipy.cluster.vq import ClusterError, kmeans2, vq
from scipy.spatial.distance import cdist

from .fcs import AnalysisError
from . import som
from .reduction import SEED, gather, integer, select_rows


@dataclass(frozen=True)
class ClusterInput:
    keys: np.ndarray           # (tube, original row), in the same order as values
    values: np.ndarray         # all parent events in feature space
    train: np.ndarray          # row positions used to fit
    features: tuple
    k: int
    epochs: int
    seed: int
    side: int
    progress: Callable | None = None


@dataclass
class Partition:
    labels: np.ndarray
    codes: np.ndarray
    nodes: np.ndarray | None = None
    groups: np.ndarray | None = None
    distances: np.ndarray | None = None


class ClusterMethod(Protocol):
    """Internal extension point. No dynamic imports or third-party execution."""
    def __call__(self, data: ClusterInput) -> Partition: ...


def kmeans(data):
    training = data.values[data.train]
    try:
        # scipy has no iteration callback. Initialize once, then continue Lloyd's
        # updates with the preceding centroids, using the same empty-cluster rule.
        if data.progress:
            data.progress("kmeans", 0, data.epochs)
        batch = 1 if data.progress else data.epochs
        codes = data.k
        for start in range(0, data.epochs, batch):
            codes, _ = kmeans2(training, codes, iter=batch, minit="matrix" if start else "++",
                               missing="raise", rng=data.seed)
            if data.progress:
                data.progress("kmeans", start + batch, data.epochs)
    except ClusterError as exc:
        raise AnalysisError("存在空簇，请减少聚类数") from exc
    if data.progress:
        data.progress("assign")
    labels, _ = vq(data.values, codes)
    if len(np.unique(labels)) != data.k:
        raise AnalysisError("存在空簇，请减少聚类数")
    return Partition(labels, codes)


def _meta(data, codes):
    # Average-linkage on the prototypes, not on UMAP coordinates. Retain empty
    # nodes so changing K never changes the grid or the event-to-node mapping.
    if data.progress:
        data.progress("meta")
    groups = cut_tree(linkage(codes, method="average"), n_clusters=[data.k])[:, 0]
    if data.progress:
        data.progress("assign")
    nodes, distances = vq(data.values, codes)
    return Partition(groups[nodes], codes, nodes, groups, distances)


def flowsom(data):
    """Online, square-grid variant of Van Gassen et al., doi:10.1002/cyto.a.22625."""
    side = data.side
    rng = np.random.default_rng(data.seed)
    count = side * side
    codes = data.values[rng.choice(data.train, count, replace=False)].astype(np.float64)
    grid = codes.reshape(side, side, -1)
    # Rectangles implement Chebyshev neighbourhoods without forming an NxN matrix.
    windows = []
    start = max(1, round(.6 * side))
    for radius in range(start + 1):
        windows.append([grid[max(0,x-radius):x+radius+1, max(0,y-radius):y+radius+1]
                        for x in range(side) for y in range(side)])
    steps = len(data.train)*data.epochs
    step = 0
    if data.progress:
        data.progress("som", 0, steps)
    for _ in range(data.epochs):
        order = rng.choice(data.train, len(data.train))
        for offset in range(0,len(order),512):
            batch = order[offset:offset+512]
            if som.advance(data.values,codes,side,batch,step,steps,start):
                step += len(batch)
            else:
                for i in batch:
                    t = step / max(1, steps-1)
                    winner = cdist(data.values[i:i+1], codes, "sqeuclidean").argmin()
                    patch = windows[int(start * (1-t))][winner]
                    patch += (.05 - .04*t) * (data.values[i] - patch)
                    step += 1
            if data.progress:
                data.progress("som", step, steps)
    return _meta(data, codes)


METHODS: dict[str, ClusterMethod] = {"kmeans": kmeans, "flowsom": flowsom}


def _ari(a, b, k):
    table = np.bincount(k*a.astype(np.int64)+b, minlength=k*k).reshape(k,k).astype(float)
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


def _positions(keys, subset):
    # Keys are sorted, unique and exactly representable by two UInt32s.
    def pack(a):
        return (a[:,0].astype(np.uint64) << 32) | a[:,1]
    return np.searchsorted(pack(keys), pack(subset))


def marker_medians(session, keys, labels, markers, k, *, progress=None):
    """Pooled, signed, linear medians at the assigned rows, independent of the fit transform."""
    integer(k, 2, 64, "K")
    if (not len(keys) or len(labels) != len(keys) or labels.min() < 0 or labels.max() >= k
            or not markers or len(set(markers)) != len(markers)):
        raise AnalysisError("Invalid phenotype data")
    if progress:
        progress("medians", 0, len(markers))
    members = [np.flatnonzero(labels == j) for j in range(k)]
    medians = [[] for _ in members]
    # Bound temporary storage even for large panels. Match Statistics precision,
    # including the midpoint of the two central events for even populations.
    for start in range(0, len(markers), 4):
        raw = gather(session, keys, markers[start:start+4], transform="linear", dtype=np.float64)
        for row, indices in zip(medians, members):
            if len(indices):
                row.extend(np.median(raw[indices], axis=0, overwrite_input=True).tolist())
        if progress:
            progress("medians", min(start + 4, len(markers)), len(markers))
    return medians


def marker_percentiles(session, keys, labels, markers, k, transform):
    """Anchor each marker to its pooled event distribution before coloring the group medians."""
    values = gather(session, keys, markers, transform=transform)
    low, high = np.quantile(values, [.01, .99], axis=0)
    width = np.where(high > low, high-low, 1)
    heat = []
    for j in range(k):
        member = labels == j
        if not member.any():
            heat.append([])
            continue
        median = np.median(values[member], axis=0)
        heat.append(np.clip((median-low)/width, 0, 1).tolist())
    return heat


def saved_medians(session, opts, *, include_heat=False):
    """Recover medians for older projects without refitting or using today's parent mask."""
    data = np.fromfile(session.directory/"assignments.u32", dtype="<u4").reshape(-1, 3)
    if not np.isin(data[:, 0], opts["indices"]).all():
        raise AnalysisError("Invalid phenotype samples")
    args = (session, data[:, :2], data[:, 2], opts.get("markers", opts["features"]), opts["k"])
    result = dict(markerMedians=marker_medians(*args))
    if include_heat:
        result["heat"] = marker_percentiles(*args, transform=opts.get("transform", "logicle"))
    return result


def cluster(session, opts, *, progress=None):
    features = opts["features"]
    method = opts.get("algorithm", "kmeans")
    som = method == "flowsom"
    if method not in METHODS or len(features) < 2:
        raise AnalysisError("聚类需要有效的方法和至少两个通道")
    side = integer(opts.get("side",10), 2, 20, "SOM grid")
    k = integer(opts["k"], 2, min(side*side,64) if som else 32, "K")
    epochs = integer(opts.get("epochs",10 if som else 30), 1, 300, "Iterations")
    seed = integer(opts.get("seed",SEED),0,2**31-1,"Seed")
    transform = opts.get("transform","logicle")
    standardize = opts.get("standardize",True)
    profile = opts.get("markers", features)
    if (type(standardize) is not bool or len(set(profile)) != len(profile)
            or not set(features) <= set(profile) <= set(session.panel.detectors)):
        raise AnalysisError("分析通道无效")
    if progress:
        progress("sample")
    keys, n = select_rows(session, dict(opts,limit=0,perTube=0,tubeLimits=None))
    if not n:
        raise AnalysisError("父门内没有事件")
    x = gather(session, keys, features, transform=transform, progress=progress)
    if progress:
        progress("scale")
    source = opts.get("prototype")
    if source is None:
        if opts.get("sourceID"):
            raise AnalysisError("Missing SOM model")
        fit_keys, _ = select_rows(session, dict(opts,limit=opts.get("limit",0)))
        train = _positions(keys,fit_keys)
        if len(train) < (side*side if som else k):
            raise AnalysisError("Training N is smaller than the grid or K")
        pool = x[train]
        sd = pool.std(axis=0,dtype=float)
        if np.count_nonzero(sd) < 2:
            raise AnalysisError("聚类至少需要两个有变化的通道")
        offset = pool.mean(axis=0,dtype=float) if standardize else np.zeros(len(features))
        scale = np.where(sd>0,sd,1) if standardize else np.ones(len(features))
        training = len(train)
        del pool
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
        train = np.empty(0,int)
    x -= offset
    x /= scale
    if not np.isfinite(x).all():
        raise AnalysisError("Nonfinite scaled data")
    runs = 3 if opts.get("stability") and source is None else 1
    def training_progress(run):
        return partial(progress, run=run, runs=runs) if progress and runs > 1 else progress

    data = ClusterInput(keys,x,train,tuple(features),k,epochs,seed,side,training_progress(1))
    part = _meta(data,codes) if source is not None else METHODS[method](data)
    labels = part.labels
    if (labels.shape != (n,) or labels.dtype.kind not in "iu" or labels.min()<0 or labels.max()>=k
            or not np.isfinite(part.codes).all()):
        raise AnalysisError("Invalid cluster assignments")
    extra = dict(training=training, backend="cytorhytm-online-som-average-v1" if som else "scipy-kmeans2-v1")
    if runs > 1:
        extra["agreement"] = []
        for i in range(1, runs):
            repeat = replace(data, seed=seed+i, progress=training_progress(i+1))
            other = METHODS[method](repeat).labels
            if progress:
                repeat.progress("agreement")
            extra["agreement"].append(_ari(labels, other, k))
    if progress:
        progress("profiles")
    if som:
        extra.update(model=dict(features=features,side=side,training=training,transform=transform,
                                standardize=standardize,codes=part.codes.tolist(),
                                offset=offset.tolist(),scale=scale.tolist()),
                     nodeGroups=part.groups.tolist(), edges=_tree(part.codes),
                     nodeCounts=np.bincount(part.nodes,minlength=side*side).tolist())
        part.nodes.astype("<u2").tofile(session.directory/"nodes.u16")
        part.distances.astype("<f4").tofile(session.directory/"distance.f32")
    # Measurement summaries include display-only markers, never used to learn the partition.
    heat = marker_percentiles(session, keys, labels, profile, k, transform)
    profiles = []
    for j in range(k):
        member = labels == j
        if not member.any():
            profiles.append([0.]*len(features))
            continue
        profiles.append(x[member].mean(0,dtype=float).tolist())
    extra["markerMedians"] = marker_medians(session, keys, labels, profile, k, progress=progress)
    if progress:
        progress("write")
    rows = []
    for i in opts["indices"]:
        start,end = keys[:,0].searchsorted([i,i+1])
        sizes = np.bincount(labels[start:end],minlength=k)
        rows.append(dict(index=i,count=int(end-start),sizes=sizes.tolist()))
    np.column_stack((keys,labels)).astype("<u4").tofile(session.directory/"clusters.u32")
    return dict(rows=rows,profiles=profiles,cycles=[],heat=heat,**extra)

"""Approximate Euclidean neighbors for the Apple silicon UMAP worker.

One 32-lane SIMD group refines one row. Each round retains 24 neighbors
and visits up to eight incoming edges per neighbor. Distances use the
original float32 features. No event-by-event distance matrix is built.
"""
from functools import lru_cache

import numpy as np

_WIDTH = 24
_REVERSE = 32 - _WIDTH
_ROUNDS = 8


def supported(shape, neighbors):
    rows, features = shape
    return (20_000 < rows <= 1_000_000 and 2 <= features <= 64
            and 12 <= neighbors <= _WIDTH)


def initial_graph(n, seed):
    """Seed with distinct non-self rows, using an isolated generator."""
    if n <= _WIDTH:
        raise ValueError("Not enough points for the search graph")
    rng = np.random.default_rng(seed)
    graph = rng.integers(0, n, size=(n, _WIDTH), dtype=np.int32)
    # Redraw only rows with a collision. Near the minimum supported n
    # these account for under 2% of all rows.
    ordered = np.sort(graph, axis=1)
    bad = (np.any(ordered[:, 1:] == ordered[:, :-1], axis=1) |
           np.any(graph == np.arange(n, dtype=np.int32)[:, None], axis=1))
    for i in np.flatnonzero(bad):
        draw = rng.choice(n - 1, _WIDTH, replace=False)
        graph[i] = draw + (draw >= i)
    return graph


def _incoming(mx, graph, iteration):
    """Group incoming edges and rotate the window for high-degree vertices."""
    n, width = graph.shape
    flat = graph.reshape(-1)
    order = mx.argsort(flat)
    counts = mx.zeros((n,), mx.int32).at[flat].add(1)
    starts = mx.cumsum(counts) - counts
    j = mx.arange(_REVERSE)[None, :]
    offset = (j + iteration * 7) % mx.maximum(counts[:, None], 1)
    pos = mx.minimum(starts[:, None] + offset, flat.size - 1)
    return mx.where(j < counts[:, None], (order[pos] // width).astype(mx.int32), -1)


# Each lane visits the same slot in the query's adjacency list, then in
# each neighbor's list. Repeated minima remove *all* occurrences of an ID.
_SOURCE = """
    uint row = thread_position_in_grid.x / 32;
    int lane = thread_position_in_grid.x % 32;
    auto x = (device const float4*)data;
    float4 query[D];
    #pragma clang loop unroll(full)
    for (int j = 0; j < D; j++) query[j] = x[row * D + j];

    float dist[K + 1];
    int ids[K + 1];
    #pragma clang loop unroll(full)
    for (int z = 0; z <= K; z++) {
        int u = z == 0 ? int(row) : graph[row * K + z - 1];
        int id = lane < K ? graph[u * K + lane] : incoming[u * (32 - K) + lane - K];
        float4 acc(0.f);
        #pragma clang loop unroll(full)
        for (int j = 0; j < D; j++) {
            float4 diff = query[j] - x[max(id, 0) * D + j];
            acc = fma(diff, diff, acc);
        }
        dist[z] = (id < 0 || id == int(row)) ? INFINITY : dot(acc, float4(1.f));
        ids[z] = id;
    }
    for (int t = 0; t < K; t++) {
        float v = INFINITY;
        int id = 0x7fffffff;
        #pragma clang loop unroll(full)
        for (int z = 0; z <= K; z++) {
            id = dist[z] < v ? ids[z] : id;
            v = min(v, dist[z]);
        }
        float best = simd_min(v);
        int winner = simd_min(best == v ? id : 0x7fffffff);
        if (lane == t) {
            outd[row * K + t] = best;
            outi[row * K + t] = winner;
        }
        #pragma clang loop unroll(full)
        for (int z = 0; z <= K; z++) if (ids[z] == winner) dist[z] = INFINITY;
    }
"""


@lru_cache(maxsize=1)
def _kernel():
    import mlx.core as mx
    return mx.fast.metal_kernel(name="cytorhytm_neighbors", input_names=["data", "graph", "incoming"],
                                output_names=["outd", "outi"], source=_SOURCE)


def _restore_events(ids, distances, owner, counts, k):
    """Expand sorted locations back to k distinct events, skipping only self."""
    n = len(owner)
    order = np.argsort(owner, kind="stable")
    starts = counts.cumsum() - counts
    event_pos = np.empty_like(order)
    event_pos[order] = np.arange(n)
    result = np.empty((n, k), dtype=np.int32)
    lengths = np.empty((n, k), dtype=np.float32)
    # Each row is a sequence of groups, starting with its own duplicates.
    # Select from their cumulative sizes without materializing all pairs.
    ranks = np.arange(k)
    for lo in range(0, n, 8192):
        end = min(lo + 8192, n)
        rows = np.arange(lo, end)
        groups = owner[rows]
        locations = np.column_stack((groups, ids[groups]))
        sizes = counts[locations]
        sizes[:, 0] -= 1
        edges = sizes.ravel().cumsum()
        prior = np.r_[0, edges[locations.shape[1]-1::locations.shape[1]][:-1]]
        targets = prior[:, None] + ranks
        slots = np.searchsorted(edges, targets, side="right")
        loc = locations.ravel()[slots]
        position = starts[loc] + targets - np.r_[0, edges][slots]
        position += (loc == groups[:, None]) & (position >= event_pos[rows, None])
        result[rows] = order[position]
        lengths[rows] = np.column_stack((np.zeros(len(rows)), distances[groups])).ravel()[slots]
    return result, lengths


def search(values, neighbors, seed):
    n, d = values.shape
    if not supported(values.shape, neighbors):
        raise ValueError("Unsupported Metal neighbor search dimensions")
    x = np.asarray(values, dtype=np.float32)
    # Keep all valid distances finite so every row can always supply K
    # distinct candidates, even in the presence of identical measurements.
    if not (np.max(x) <= 1e17 and np.min(x) >= -1e17):
        raise ValueError("Input outside the Metal distance range")
    # Build the search graph on distinct locations. Otherwise a group of
    # identical rows can fill all candidate slots before the graph converges.
    x = np.ascontiguousarray(x) + np.float32(0)  # normalize signed zero
    keys = x.view(np.dtype((np.void, d * x.itemsize))).reshape(-1)
    _, first, owner, counts = np.unique(keys, return_index=True, return_inverse=True, return_counts=True)
    if len(first) == n:
        return _search_unique(x, neighbors, seed)
    points = x[first]
    if len(points) <= _WIDTH:
        dist = np.linalg.norm(points[:, None] - points[None, :], axis=-1)
        np.fill_diagonal(dist, np.inf)
        ids = np.argsort(dist, axis=1)[:, :min(len(points)-1, neighbors)]
        distances = np.take_along_axis(dist, ids, axis=1)
    else:
        ids, distances = _search_unique(points, neighbors, seed)
    return _restore_events(ids, distances, owner.ravel(), counts, neighbors)


def _search_unique(x, neighbors, seed):
    import mlx.core as mx
    n, d = x.shape
    data = mx.array(np.pad(x, ((0, 0), (0, -d % 4))))
    graph = mx.array(initial_graph(n, seed))
    kernel = _kernel()
    for iteration in range(_ROUNDS):
        incoming = _incoming(mx, graph, iteration)
        distances, graph = kernel(
            inputs=[data, graph, incoming], template=[("K", _WIDTH), ("D", data.shape[1] // 4)],
            grid=(32 * n, 1, 1), threadgroup=(128, 1, 1),
            output_shapes=[(n, _WIDTH)] * 2, output_dtypes=[mx.float32, mx.int32])
        mx.eval(graph, distances)
    return np.array(graph[:, :neighbors]), np.array(mx.sqrt(distances[:, :neighbors]))


def layout(model, graph, callback):
    """Pass only the requested k neighbors to the pinned mlx-vis 0.7 layout."""
    import mlx.core as mx
    indices, distances = graph
    n = len(indices)
    edges = model._fuzzy_simplicial_set(indices, distances, n)
    a, b = model._find_ab_params(model.spread, model.min_dist)
    mx.random.seed(model.random_state)
    initial = model._spectral_init(*edges, n)
    mx.eval(initial)
    return np.array(model._optimize(*edges, initial, a, b, n, epoch_callback=callback))

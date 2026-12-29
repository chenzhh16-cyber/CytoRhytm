"""Exact order statistics for multiple markers in row-major FCS snapshots."""
import ctypes as ct
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache

import numpy as np

from . import som
from .cache import ColumnCache, ram, worker_budget
from .fcs import AnalysisError, ColumnMatrix

MIN_ROWS = 500_000
BINS = 2048


@lru_cache(maxsize=1)
def _kernel():
    try:
        func = som._library().marker_bins
    except AttributeError:
        return None
    ptr, size = ct.c_void_p, ct.c_size_t
    func.argtypes = [ptr, size, size, ptr, ptr, size, ptr, size, size, ct.c_int, ct.c_uint, ptr, ptr]
    func.restype = ct.c_int
    return func


def eligible(session, n, markers):
    return (MIN_ROWS <= n < 2**32 and len(markers) >= 6
            and isinstance(session.columns, ColumnCache) and _kernel() is not None)


def _refine(hist, prefix, ranks, shift, k, empty):
    # Before the first split the global histogram is just the sum of groups.
    if shift == 22 and len(hist) > k:
        hist[k:, :, 0] = hist[:k, :, 0].sum(axis=0, dtype=np.uint32)
    # Sentinels for absent groups never participate in global counts.
    hist[empty, :, 0, 0] = 1
    np.cumsum(hist, axis=-1, dtype=np.uint32, out=hist)
    shared = prefix[:, :, 0] == prefix[:, :, 1]
    np.copyto(hist[:, :, 1], hist[:, :, 0], where=shared[..., None])
    # Zero-based rank: choose the first bin whose cumulative count exceeds it.
    bins = (hist <= ranks[..., None]).sum(axis=-1)
    if np.any(bins == BINS):
        raise AnalysisError("Invalid marker rank")
    lower = np.take_along_axis(hist, np.maximum(bins-1, 0)[..., None], axis=-1)[..., 0]
    ranks -= np.where(bins > 0, lower, 0).astype(np.uint32)
    prefix <<= 11
    prefix |= bins.astype(np.uint32)


def select(session, blocks, labels, markers, counts, bounds, progress=None):
    """Read every requested channel together. Three passes resolve all 32 bits.

    Input blocks have validated tube IDs and strictly ordered, in-bounds rows.
    Never reinterpret software compensation, acquisition scaling or foreign
    byte order as native float32. The caller retains its float64 fallback.
    """
    kernel = _kernel()
    sources = {}
    usable = np.ones(len(markers), dtype=bool)
    for block, _ in blocks:
        i = block.slot
        if i in sources:
            continue
        tube = session.prepared[i]
        data = tube.corrected
        if not isinstance(data, ColumnMatrix):
            return {}
        ids = [tube.sample.detectors.index(name) for name in markers]
        source = data._source
        if (source.dtype != np.float32 or not source.flags.c_contiguous
                or len(source) > 2**32):
            return {}
        usable &= [data.unscaled_column(j) is not None for j in ids]
        sources[i] = source, np.array(ids, dtype=np.uint32)

    # A single gain-adjusted marker must not force the remaining panel to
    # take the scalar path. Only those excluded columns use float64 selection.
    if usable.sum() < 6:
        return {}
    sources = {i: (data, ids[usable]) for i, (data, ids) in sources.items()}
    names = [name for name, keep in zip(markers, usable) if keep]
    k, d = len(counts), len(names)
    targets = k + (2 if bounds is not None else 0)
    shape = targets, d, 2, BINS
    # One private histogram per reader. Reduce deterministically after a pass.
    budget = min(256 << 20, ram() // 32)
    # Reserve another histogram for reduction and rank comparisons.
    workers = min(worker_budget(65536, len(blocks)), budget // (4 * np.prod(shape)) - 1)
    if workers < 1:
        return {}
    workers = int(workers)
    histograms = np.empty((workers, *shape), dtype=np.uint32)
    prefix = np.zeros(shape[:-1], dtype=np.uint32)
    ranks = np.empty_like(prefix)
    ranks[:k, :, 0] = (np.maximum(counts-1, 0)//2)[:, None]
    ranks[:k, :, 1] = (counts//2)[:, None]
    if bounds is not None:
        ranks[k:] = bounds[:, None, :]

    def scan(lane, shift):
        hist = histograms[lane]
        hist.fill(0)
        for block, offset in blocks[lane::workers]:
            source, cols = sources[block.slot]
            n = block.stop - block.start
            group = np.require(labels[offset:offset+n], dtype=np.uint8, requirements=['C', 'A'])
            rows = None
            if isinstance(block.rows, slice):
                source = source[block.rows]
            else:
                rows = np.require(block.rows, dtype=np.uint32, requirements=['C', 'A'])
            if not kernel(source.ctypes.data, *source.shape, rows.ctypes.data if rows is not None else None,
                          group.ctypes.data, n, cols.ctypes.data, d, k, bounds is not None,
                          shift, prefix.ctypes.data, hist.ctypes.data):
                raise AnalysisError("Invalid marker block")

    with ThreadPoolExecutor(workers, thread_name_prefix="marker") as pool:
        for step, shift in enumerate((22, 11, 0), 1):
            list(pool.map(scan, range(workers), [shift]*workers))
            summed = histograms[0]
            for other in histograms[1:]:
                summed += other
            _refine(summed, prefix, ranks, shift, k, np.flatnonzero(counts == 0))
            if progress:
                progress("medians", step, 3 + len(markers))
    bits = prefix ^ np.where(prefix >> 31, np.uint32(0x80000000), np.uint32(0xffffffff))
    return dict(zip(names, bits.view(np.float32).transpose(1, 0, 2)))

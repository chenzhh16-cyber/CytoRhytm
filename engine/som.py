"""Optional accelerators for online SOM training and batched prototype search."""
import ctypes as ct
from functools import lru_cache
from pathlib import Path
import sys
import numpy as np


# Avoid starting Metal for small previews. Each input, score or membership
# matrix is at most 16 MiB, irrespective of event count or grid size.
METAL_MIN_ROWS = 16_384
METAL_MATRIX_BYTES = 16 << 20
METAL_ERRORS = (ImportError, OSError, RuntimeError, MemoryError, AttributeError, ValueError)


@lru_cache(maxsize=1)
def metal():
    """MLX can fail at import itself on Macs without an accessible GPU."""
    try:
        import mlx.core as mx
        if mx.metal.is_available():
            return mx
    except METAL_ERRORS:
        pass
    return None


def metal_blocks(mx, values, codes, *, update=False):
    """Yield one evaluated block at a time. Negative IDs need a CPU recheck."""
    k, d = codes.shape
    rows = min(131_072, METAL_MATRIX_BYTES // (4 * max(k, d)))
    if not rows or 4 * k * d > METAL_MATRIX_BYTES:
        raise ValueError("Prototype matrix exceeds Metal budget")
    c = np.asarray(codes, dtype=np.float64)
    norms = np.einsum("ij,ij->i", c, c)
    # Float32 dot products and conversion of double-precision SOM prototypes
    # can reverse close comparisons. Include the common ||x||² in the error
    # bound, but leave it out of the scores to reduce cancellation.
    epsilon = float(16 * d * np.finfo(np.float32).eps)
    with mx.stream(mx.gpu):
        centers = mx.array(c.astype(np.float32))
        bias = mx.array(norms.astype(np.float32))
        for start in range(0, len(values), rows):
            sl = slice(start, start + rows)
            x = mx.array(np.ascontiguousarray(values[sl], dtype=np.float32))
            scores = bias - 2.0 * (x @ centers.T)
            tolerance = epsilon * (mx.sum(x * x, axis=1) + float(norms.max()))
            limit = mx.min(scores, axis=1) + tolerance
            unique = mx.sum(scores <= limit[:, None], axis=1) == 1
            ids = mx.where(unique & mx.isfinite(limit), mx.argmin(scores, axis=1).astype(mx.int32), -1)
            if update:
                # Dense reductions avoid unordered atomic additions. Ambiguous
                # rows have no membership here and are added once on the host.
                membership = (ids[:, None] == mx.arange(k)).astype(mx.float32)
                sums = membership.T @ x
                counts = mx.sum(membership, axis=0)
                mx.eval(ids, sums, counts)
                yield sl, np.asarray(ids), np.asarray(sums), np.asarray(counts)
            else:
                mx.eval(ids)
                yield sl, np.asarray(ids), None, None


@lru_cache(maxsize=1)
def _library():
    if getattr(sys, "frozen", False):
        path = Path(__file__).with_name("som.dylib")
    else:
        path = Path(__file__).resolve().parents[1] / ".cytorhytm" / "native" / "som.dylib"
        if not path.is_file() or path.stat().st_mtime < Path(__file__).with_suffix(".c").stat().st_mtime:
            return None
    try:
        return ct.CDLL(str(path))
    except OSError:
        return None


@lru_cache(maxsize=1)
def kernel():
    try:
        func = _library().som_steps_v2
    except (OSError, AttributeError):
        return None
    size = ct.c_size_t
    func.argtypes = [ct.c_void_p, size, size, ct.c_void_p, size, ct.c_void_p, size, size, size, size, ct.c_void_p]
    func.restype = ct.c_int
    return func


@lru_cache(maxsize=1)
def _resolve_kernel():
    try:
        func = _library().som_resolve
    except AttributeError:
        return None
    ptr, size = ct.c_void_p, ct.c_size_t
    func.argtypes = [ptr, size, size, ptr, size, ptr, ptr]
    func.restype = ct.c_int
    return func


def resolve_standard(values, codes, ids, close, distances):
    """Recheck ties and compute distances for one standard FlowSOM block."""
    fn = _resolve_kernel()
    if (fn is None or values.ndim != 2 or codes.ndim != 2 or values.shape[1] != codes.shape[1]
            or values.dtype != np.float32 or codes.dtype != np.float64
            or ids.shape != (len(values),) or ids.dtype != np.int32 or not ids.flags.writeable):
        return False
    if distances is not None and (distances.shape != ids.shape or distances.dtype != np.float64
                                  or not distances.flags.writeable):
        return False
    arrays = [values, codes, ids]
    if distances is not None:
        arrays.append(distances)
    if not all(a.flags.c_contiguous and a.flags.aligned for a in arrays):
        return False
    if any(np.may_share_memory(a, b) for i, a in enumerate(arrays) for b in arrays[max(i+1, 2):]):
        return False
    ids[close] = -1
    return bool(fn(values.ctypes.data, *values.shape, codes.ctypes.data, len(codes),
                   ids.ctypes.data, None if distances is None else distances.ctypes.data))


@lru_cache(maxsize=1)
def _sums_kernel():
    try:
        func = _library().cluster_sums
    except AttributeError:
        return None
    func.argtypes = [ct.c_void_p, ct.c_size_t, ct.c_size_t, ct.c_void_p, ct.c_size_t, ct.c_void_p]
    func.restype = ct.c_int
    return func


def accumulate(values, labels, sums):
    """Accumulate one contiguous block or leave sums unchanged for NumPy."""
    fn = _sums_kernel()
    if (fn is None or values.ndim != 2 or sums.ndim != 2 or values.shape[1] != sums.shape[1]
            or labels.shape != (len(values),) or labels.dtype != np.uint8
            or values.dtype != np.float32 or sums.dtype != np.float64 or not sums.flags.writeable
            or not all(a.flags.c_contiguous and a.flags.aligned for a in (values, labels, sums))
            or np.may_share_memory(sums, values) or np.may_share_memory(sums, labels)):
        return False
    return bool(fn(values.ctypes.data, *values.shape, labels.ctypes.data, len(sums), sums.ctypes.data))


def advance(values, codes, side, order, first, steps, radius, schedule=None):
    fn = kernel()
    if fn is None or values.dtype != np.float32 or not values.flags.c_contiguous:
        return False
    if (codes.shape != (side*side,values.shape[1]) or codes.dtype != np.float64
            or not codes.flags.c_contiguous or not codes.flags.writeable):
        return False
    rows = np.ascontiguousarray(order, dtype=np.int64)
    if schedule is not None and (schedule.shape != (3,) or schedule.dtype != np.float64
                                 or not schedule.flags.c_contiguous or not schedule.flags.writeable):
        return False
    scratch = codes.copy()
    if not fn(values.ctypes.data, *values.shape, scratch.ctypes.data, side, rows.ctypes.data,
              len(rows), first, steps, radius, None if schedule is None else schedule.ctypes.data):
        return False
    codes[:] = scratch
    return True


@lru_cache(maxsize=1)
def _histogram_kernel():
    try:
        func = _library().uniform_counts
    except AttributeError:
        return None
    func.argtypes = [ct.c_void_p, ct.c_size_t, ct.c_void_p, ct.c_size_t, ct.c_void_p]
    func.restype = ct.c_int
    return func


def histogram(values, bins, bounds):
    """Uniform counts with the same float64 edges and endpoint rules as NumPy."""
    if (values.ndim == 1 and values.size >= 4096 and values.dtype == np.float64
            and values.flags.c_contiguous and values.flags.aligned and 0 < bins <= 65536):
        fn = _histogram_kernel()
        if fn is not None:
            left, right = bounds
            edges = np.linspace(left, right, bins+1, dtype=np.float64)
            # Preserve NumPy's handling of degenerate ranges and collapsed bins.
            if np.all(edges[1:] > edges[:-1]):
                counts = np.zeros(bins, dtype=np.intp)
                if fn(values.ctypes.data, len(values), edges.ctypes.data, bins, counts.ctypes.data):
                    return counts
    return np.histogram(values, bins=bins, range=bounds)[0]

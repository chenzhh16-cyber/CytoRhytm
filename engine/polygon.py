"""Optional exact polygon accelerator for desktop builds."""
import ctypes as ct
from functools import lru_cache
from pathlib import Path
import sys

import numpy as np


@lru_cache(maxsize=1)
def kernel():
    source = Path(__file__)
    if getattr(sys, "frozen", False):
        path = source.with_suffix(".dylib")
    else:
        path = source.resolve().parents[1] / ".cytorhytm" / "native" / "polygon.dylib"
        if not path.is_file() or path.stat().st_mtime < source.with_suffix(".c").stat().st_mtime:
            return None
    try:
        fn = ct.CDLL(str(path)).polygon_contains
    except (OSError, AttributeError):
        return None
    fn.argtypes = [ct.c_void_p, ct.c_void_p, ct.c_size_t, ct.c_void_p, ct.c_size_t, ct.c_void_p]
    fn.restype = ct.c_int
    return fn


def contains(x, y, vertices):
    fn = kernel()
    if (fn is None or x.ndim != 1 or x.shape != y.shape or x.dtype != np.float64
            or y.dtype != np.float64 or vertices.ndim != 2 or vertices.shape[1] != 2):
        return None
    x, y, vertices = (np.require(a, dtype=np.float64, requirements=["C", "A"]) for a in (x, y, vertices))
    result = np.empty(len(x), dtype=bool)
    if fn(x.ctypes.data, y.ctypes.data, len(x), vertices.ctypes.data, len(vertices), result.ctypes.data):
        return result
    return None

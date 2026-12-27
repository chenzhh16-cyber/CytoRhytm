"""Optional native kernel. The bundled library is built from som.c."""
import ctypes as ct
from functools import lru_cache
from pathlib import Path
import sys
import numpy as np


@lru_cache(maxsize=1)
def kernel():
    if getattr(sys, "frozen", False):
        path = Path(__file__).with_name("som.dylib")
    else:
        path = Path(__file__).resolve().parents[1] / ".cytorhytm" / "native" / "som.dylib"
        if not path.is_file() or path.stat().st_mtime < Path(__file__).with_suffix(".c").stat().st_mtime:
            return None
    try:
        func = ct.CDLL(str(path)).som_steps
    except (OSError, AttributeError):
        return None
    size = ct.c_size_t
    func.argtypes = [ct.c_void_p, size, size, ct.c_void_p, size, ct.c_void_p, size, size, size, size]
    func.restype = ct.c_int
    return func


def advance(values, codes, side, order, first, steps, radius):
    fn = kernel()
    if fn is None or values.dtype != np.float32 or not values.flags.c_contiguous:
        return False
    if (codes.shape != (side*side,values.shape[1]) or codes.dtype != np.float64
            or not codes.flags.c_contiguous or not codes.flags.writeable):
        return False
    rows = np.ascontiguousarray(order, dtype=np.int64)
    scratch = codes.copy()
    if not fn(values.ctypes.data, *values.shape, scratch.ctypes.data, side, rows.ctypes.data,
              len(rows), first, steps, radius):
        return False
    codes[:] = scratch
    return True

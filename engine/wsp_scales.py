"""Reproducible per-gate WSP transforms. Keys also travel with CLI gate plans."""
from functools import lru_cache

import numpy as np
from flowutils import transforms

from .fcs import AnalysisError


@lru_cache(maxsize=64)
def _biex(top, width, positive, negative):
    # Derived from the FlowKit 1.3.2 biexponential LUT (Scott White, BSD-3-Clause,
    # see third_party/FlowKit-LICENSE.txt). Solve the root by bisection.
    if not (0 < top <= 1e100 and -1e15 <= width <= -1 and
            0 < positive <= 30 and 0 <= negative <= 30):
        raise AnalysisError("Invalid WSP biex parameters")
    half = np.log10(-width)/2
    extra = negative + half
    zero = min(2048, int(4096*extra/(positive + negative)))
    decades = extra*4096/zero if zero else positive-half
    if not 0 < decades < 100:
        raise AnalysisError("Invalid WSP biex width")
    b = np.log(10.)*decades
    w = half/decades
    lo, hi = 0., b
    for _ in range(60):
        d = (lo+hi)/2
        if 2*np.log(d/b)+w*(b+d) > 0:
            hi = d
        else:
            lo = d
    fraction = np.arange(4097)/4097
    value = np.exp(fraction*b)-np.exp((b+d)*(w+extra/decades)-fraction*d)
    value = (value-value[zero])*(top/np.exp(b))
    value[:zero] = -value[zero+1:2*zero+1][::-1]
    if not np.all(np.diff(value) > 0) or not np.isfinite(value).all():
        raise AnalysisError("Invalid WSP biex range")
    return value, np.arange(4097,dtype=float)


@lru_cache(maxsize=256)
def parameters(key):
    try:
        token, kind, *raw = key.split(":")
        p = tuple(map(float,raw))
        if token != "wsp" or not np.isfinite(p).all():
            raise ValueError
        if kind == "logicle":
            t,w,m,a = p
            if not (0 < t <= 1e100 and 0 < m <= 30 and 0 <= w*2 <= m and -w <= a <= m-2*w):
                raise ValueError
        elif kind == "biex":
            _biex(*p)
        elif kind == "log":
            offset, decades = p
            if not (offset > 0 and 0 < decades <= 30):
                raise ValueError
        elif kind == "asinh":
            t,m,a = p
            if not (0 < t <= 1e100 and 0 < m <= 30 and 0 <= a <= 30):
                raise ValueError
        else:
            raise ValueError
        return kind,p
    except (TypeError,ValueError,OverflowError) as exc:
        raise AnalysisError("Unsupported WSP transformation") from exc


def transform(raw, key, inverse=False):
    kind,p = parameters(key)
    data = np.asarray(raw,dtype=float)
    if kind == "logicle":
        t,w,m,a = p
        from .analysis import logicle_column
        if inverse:
            return transforms.logicle_inverse(data,None,t=t,w=w,m=m,a=a)
        return logicle_column(data,t,w,m,a)
    if kind == "biex":
        v,b = _biex(*p)
        return np.interp(data,b,v) if inverse else np.interp(data,v,b)
    if kind == "log":
        offset,decades = p
        return offset*10**(data*decades) if inverse else np.log10(np.maximum(data,offset)/offset)/decades
    t,m,a = p
    cofactor = t / np.sinh(m*np.log(10.))
    return np.sinh(data)*cofactor if inverse else np.arcsinh(data/cofactor)

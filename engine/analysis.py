"""Compensation and per-channel transforms in each sample's original column order."""
from dataclasses import dataclass
from concurrent.futures import ThreadPoolExecutor
from threading import current_thread, main_thread
from math import isfinite
from functools import lru_cache

import numpy as np
from flowutils import compensate, transforms

from .fcs import AnalysisError, ColumnMatrix, Sample, freeze_correction
from .cache import worker_budget


def fields(obj, allowed, context, required=()):
    if not isinstance(obj, dict):
        raise AnalysisError(f"{context} 需要一个 JSON 对象")
    extra = obj.keys() - set(allowed)
    missing = set(required) - obj.keys()
    if extra:
        raise AnalysisError(f"{context} 存在未知参数 {sorted(extra)}")
    if missing:
        raise AnalysisError(f"{context} 缺少参数 {sorted(missing)}")


def number(value, context):
    if type(value) not in (int, float) or not isfinite(value):
        raise AnalysisError(f"{context} 必须是有限数值")
    return float(value)


def _validate_matrix(channels, names, matrix):
    if (not isinstance(names, list) or not names or not all(isinstance(x, str) for x in names)
            or len(set(names)) != len(names) or matrix.shape != (len(names), len(names))
            or not np.isfinite(matrix).all()):
        raise AnalysisError("补偿矩阵的通道、尺寸或系数无效")
    detectors = tuple(c.detector for c in channels)
    indices = []
    for name in names:
        if name not in detectors:
            raise AnalysisError(f"补偿矩阵包含未知探测器 {name}")
        idx = detectors.index(name)
        if channels[idx].role != "signal":
            raise AnalysisError(f"补偿矩阵不能包含散射或时间通道 {name}")
        indices.append(idx)
    if np.linalg.matrix_rank(matrix) != len(names):
        raise AnalysisError("补偿矩阵不可逆")
    return names, indices, matrix


def _embedded_matrix(channels, values):
    if not values:
        raise AnalysisError("文件无 SPILL 或 SPILLOVER 补偿矩阵")
    if len(set(values)) > 1:
        raise AnalysisError("内置 SPILL 和 SPILLOVER 不一致，请显式提供矩阵")
    try:
        matrix, names = compensate.get_spill(values[0])
    except (ValueError, IndexError, OverflowError) as exc:
        raise AnalysisError("内置补偿矩阵格式错误") from exc
    return _validate_matrix(channels, names, matrix)


@lru_cache(maxsize=256)
def _matrix_status(channels, values):
    # Cache metadata only. A cached Sample would retain the entire DATA block.
    try:
        names, _, matrix = _embedded_matrix(channels, values)
        if not np.allclose(matrix.diagonal(), 1, rtol=0, atol=1e-6) or np.linalg.cond(matrix) > 1e8:
            return "invalid"
        if np.array_equal(matrix, np.eye(len(names))):
            return "identity"
    except (AnalysisError, np.linalg.LinAlgError, FloatingPointError):
        return "invalid"
    return "embedded"


def automatic_mode(sample):
    if sample.processing_hint:
        return sample.processing_hint
    if not sample.spill:
        return "missing"
    return _matrix_status(sample.channels, tuple(sample.spill.values()))


def _matrix(sample, config):
    if config.get("source") == "embedded":
        if "matrix" in config or "detectors" in config:
            raise AnalysisError("内置与外部补偿矩阵不能同时指定")
        return _embedded_matrix(sample.channels, tuple(sample.spill.values()))
    if config.get("source") != "explicit":
        raise AnalysisError("未补偿样本必须指定 embedded、explicit 或 none")
    raw = config.get("matrix")
    if not isinstance(raw, list) or any(not isinstance(row, list) for row in raw):
        raise AnalysisError("需要二维补偿矩阵")
    matrix = np.array([[number(x, "补偿系数") for x in row] for row in raw])
    return _validate_matrix(sample.channels, config.get("detectors"), matrix)


def adjust(sample, data, residual):
    """Rows of S are sources, columns are receivers. Solve corrected @ S = baseline."""
    fields(residual, {"detectors", "matrix"}, "微调矩阵", ["detectors", "matrix"])
    names, indices, matrix = _matrix(sample, dict(residual, source="explicit"))
    if (len(names) < 2 or set(names) != {c.detector for c in sample.channels if c.role == "signal"}
            or not np.all(matrix.diagonal() == 1) or np.linalg.cond(matrix) > 1e8):
        raise AnalysisError("微调矩阵必须包含全部信号通道，对角线为 100%，且数值稳定")
    corrected = compensate.compensate(data, matrix, indices)
    if not np.isfinite(corrected).all():
        raise AnalysisError("补偿产生非有限数值")
    return corrected


def _compensate(sample, config, rows=slice(None)):
    data = sample.acquired if isinstance(rows, slice) and rows == slice(None) else sample.acquired[rows]
    fields(config, {"state", "source", "matrix", "detectors", "residual"}, "补偿", ["state"])
    state = config["state"]
    source = config.get("source")
    if state not in ("uncompensated", "compensated"):
        raise AnalysisError("补偿状态待确认，请明确指定 uncompensated 或 compensated")
    if state == "compensated" and source not in (None, "none"):
        raise AnalysisError("样本已补偿，不能重复补偿")
    if source == "none" or state == "compensated":
        if "matrix" in config or "detectors" in config:
            raise AnalysisError("禁用补偿时不能再指定矩阵")
        return data, {"state": state, "source": "none", "applied": False}
    names, indices, matrix = _matrix(sample, config)
    corrected = compensate.compensate(data, matrix, indices)
    if not np.isfinite(corrected).all():
        raise AnalysisError("补偿产生非有限数值")
    return corrected, {"state": state, "source": source, "applied": True,
                       "detectors": names, "matrix": matrix.tolist()}


@lru_cache(maxsize=1)
def _logicle_kernel():
    # The pinned extension's Python wrapper holds the GIL for the entire
    # column. CDLL releases it around the same reentrant C routine.
    import ctypes as ct
    import flowutils
    if flowutils.__version__ != "1.2.2":
        return None
    try:
        fn = ct.CDLL(transforms.logicle_c.__file__).logicle_scale
    except (AttributeError, OSError, TypeError):
        return None
    fn.argtypes = [ct.c_double] * 4 + [ct.c_void_p, ct.c_int]
    fn.restype = None
    return fn


def logicle_column(data, t, w, m, a):
    fn = _logicle_kernel() if data.ndim == 1 and 4096 <= data.size < 2**31 else None
    if fn is None:
        return transforms.logicle(data, None, t=t, m=m, w=w, a=a)
    result = np.array(data, dtype=np.float64, order="C", copy=True)
    # Plot requests run one column at a time on the worker's main thread.
    # Partition that private copy in place. Already-parallel gates and feature
    # jobs must never start another layer of workers.
    workers = 1
    if result.size >= 131072 and current_thread() is main_thread():
        workers = worker_budget(65536, result.size // 65536, transforms=True)
    def scale(part):
        fn(t, w, m, a, part.ctypes.data, part.size)
    if workers > 1:
        with ThreadPoolExecutor(workers, thread_name_prefix="logicle") as pool:
            list(pool.map(scale, np.array_split(result, workers)))
    else:
        scale(result)
    return result


def _transform(data, rule):
    if not isinstance(rule, dict):
        raise AnalysisError("变换需要 JSON 对象")
    kind = rule.get("kind")
    if kind == "wsp":
        from .wsp_scales import transform
        fields(rule, {"kind","key"}, "WSP", ["key"])
        return transform(data,rule["key"])
    if kind == "asinh":
        fields(rule, {"kind", "cofactor"}, "asinh", ["cofactor"])
        cofactor = number(rule["cofactor"], "cofactor")
        if cofactor <= 0:
            raise AnalysisError("asinh cofactor 必须大于 0")
        return np.arcsinh(data / cofactor)
    if kind == "linear":
        fields(rule, {"kind", "t", "a"}, "linear", ["t", "a"])
        t, a = (number(rule[k], k) for k in ("t", "a"))
        if t <= 0 or not 0 <= a <= t:
            raise AnalysisError("linear 参数需满足 t > 0 且 0 ≤ a ≤ t")
        return (data + a) / (t + a)
    if kind == "logicle":
        keys = ("t", "m", "w", "a")
        fields(rule, {"kind", *keys}, "logicle", keys)
        t, m, w, a = (number(rule[k], k) for k in keys)
        if t <= 0 or m <= 0 or not 0 <= 2*w <= m or not -w <= a <= m-2*w:
            raise AnalysisError("Logicle 参数范围无效")
        return logicle_column(data, t, w, m, a)
    raise AnalysisError(f"未知变换 {kind}")


@dataclass(frozen=True, eq=False)
class Prepared:
    sample: Sample
    corrected: np.ndarray | ColumnMatrix
    values: np.ndarray | ColumnMatrix
    compensation: dict
    time_axis: dict | None = None


def prepare(sample: Sample, compensation, scales, *, time_axis=None):
    """Always start with the source, never with the last transformed result."""
    if not isinstance(sample, Sample):
        raise AnalysisError("只能处理原始样本，不能重复补偿")
    try:
        with np.errstate(over="raise", invalid="raise", divide="raise"):
            corrected, details = _compensate(sample, compensation)
            if "residual" in compensation:
                corrected = adjust(sample, corrected, compensation["residual"])
                details["residual"] = compensation["residual"]
            if time_axis is not None:
                fields(time_axis, {"gain","minimum","maximum"}, "WSP Time", ["gain"])
                gain = number(time_axis["gain"], "Time gain")
                if gain <= 0:
                    raise AnalysisError("Invalid WSP time gain")
                if "minimum" in time_axis or "maximum" in time_axis:
                    if number(time_axis.get("minimum"),"min") >= number(time_axis.get("maximum"),"max"):
                        raise AnalysisError("Invalid WSP time range")
                indices = [i for i,c in enumerate(sample.channels) if c.role == "time"]
                if len(indices) != 1:
                    raise AnalysisError("Missing WSP Time channel")
                i = indices[0]
                # Compensation already owns a new array. Copy only when using
                # a view of the acquisition data or a read-only result.
                if not corrected.flags.owndata or not corrected.flags.writeable:
                    corrected = corrected.copy()
                # Start at acquisition ticks. sample.acquired already includes TIMESTEP.
                corrected[:,i] = sample.raw[:,i] * gain
            fields(scales, sample.detectors, "变换通道")
            corrected = freeze_correction(corrected)
            values = corrected.copy() if scales else corrected
            for name, rule in scales.items():
                i = sample.detectors.index(name)
                values[:, i] = _transform(corrected[:, i], rule)
                if not np.isfinite(values[:, i]).all():
                    raise AnalysisError(f"{name} 变换产生非有限数值")
            if isinstance(corrected, np.ndarray):
                corrected.setflags(write=False)
            if values is not corrected:
                values.setflags(write=False)
            return Prepared(sample, corrected, values, details, time_axis)
    except (ValueError, OverflowError, FloatingPointError, np.linalg.LinAlgError) as exc:
        raise AnalysisError(f"{sample.name} 处理失败，{exc}") from exc

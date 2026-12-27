"""Read-only FCS ingestion. Source columns are one-based, event rows zero-based."""
from dataclasses import dataclass, field
from hashlib import sha256
from pathlib import Path
import re
from copy import copy
import mmap
import shutil
import tempfile
import struct
import warnings

from flowio import FlowData
from flowio.exceptions import FCSParsingError, FlowIOException, MultipleDataSetsError
import numpy as np


class AnalysisError(ValueError):
    """A file, panel or plan that cannot be interpreted unambiguously."""


@dataclass(frozen=True)
class Channel:
    number: int
    detector: str
    marker: str
    role: str
    unit: str
    gain: float
    amplification: tuple[float, float]
    value_range: float


@dataclass(frozen=True, eq=False)
class Sample:
    name: str
    fingerprint: str
    version: str
    channels: tuple[Channel, ...]
    timestep: float | None
    spill: dict[str, str]
    raw: np.ndarray = field(repr=False)
    acquired: np.ndarray = field(repr=False)

    @property
    def id(self):
        return "s_" + self.fingerprint[:20]

    @property
    def detectors(self):
        return tuple(c.detector for c in self.channels)


def _role(detector):
    name = detector.upper()
    if name == "TIME":
        return "time"
    if re.match(r"^(FSC|SSC)(?:[-_ ]|$)", name):
        return name[:3].lower()
    # Includes non-fluorescent auxiliary parameters. Do not infer a marker.
    return "signal"


def _channels(f):
    if len(f.channels) != f.channel_count or any(i not in f.channels for i in range(1, f.channel_count + 1)):
        raise AnalysisError("通道编号与 $PAR 不符，请检查 $PnN")
    result = []
    seen = {}
    for i in range(1, f.channel_count + 1):
        ch = f.channels[i]
        name = ch["pnn"].strip()
        if not name:
            raise AnalysisError(f"第 {i} 列缺少探测器名")
        if name.casefold() in seen:
            raise AnalysisError(f"探测器 {name} 重名，列 {seen[name.casefold()]} 和 {i}")
        seen[name.casefold()] = i
        if not np.isfinite([ch["png"], ch["pnr"], *ch["pne"]]).all() or ch["pnr"] <= 0:
            raise AnalysisError(f"第 {i} 列 {name} 的采集参数无效")
        result.append(Channel(i, name, ch["pns"].strip(), _role(name),
                              f.text.get(f"p{i}u", "").strip(), ch["png"],
                              tuple(ch["pne"]), ch["pnr"]))
    return tuple(result)


# Keep small panels in RAM. Large matrices are read-only snapshots, never
# mappings of a mutable user file (which may be replaced or truncated).
MAP_BYTES = 32 << 20


def backing_store(size):
    if size < MAP_BYTES:
        return None
    try:
        path = tempfile.gettempdir()
        if shutil.disk_usage(path).free > size + (2 << 30):
            return tempfile.TemporaryFile(dir=path)
    except OSError:
        pass
    return None


def mapped_array(stream, shape):
    stream.flush()
    view = mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ)
    return np.ndarray(shape, dtype=np.float64, buffer=view)


def event_matrix(f, preprocess):
    shape = (f.event_count, f.channel_count)
    store = backing_store(f.event_count * f.channel_count * 8)
    if store is None:
        result = f.as_array(preprocess=preprocess)
        if not np.isfinite(result).all():
            raise AnalysisError("数据存在非有限数值，未删除或替换任何事件")
        return result
    # Keep FlowIO's integer decoding and exact gain/log/time preprocessing.
    # Hashing, decoding and validation still cover every row on first import.
    with store:
        block = copy(f)
        width = max(1, (4 << 20) // (8*f.channel_count)) * f.channel_count
        for start in range(0, len(f.events), width):
            block.events = f.events[start:start+width]
            data = block.as_array(preprocess=preprocess)
            if not np.isfinite(data).all():
                raise AnalysisError("数据存在非有限数值，未删除或替换任何事件")
            store.write(memoryview(data).cast("B"))
        return mapped_array(store, shape)


def freeze_correction(data):
    # Already a view of the acquisition snapshot for unmixed panels.
    if data.dtype == np.float64 and data.flags.c_contiguous and data.flags.owndata:
        store = backing_store(data.nbytes)
        if store is not None:
            with store:
                store.write(memoryview(data).cast("B"))
                return mapped_array(store, data.shape)
    return data


def _read(path: Path):
    with path.open("rb") as stream:
        header = stream.read(58)
        if len(header) < 58 or header[:6] not in (b"FCS3.0", b"FCS3.1"):
            raise AnalysisError("需要 FCS 3.0 或 3.1 单数据集文件")
        if header[10:18].strip() and int(header[10:18]) < 58:
            raise AnalysisError("TEXT 起始位置无效")
        stream.seek(0)
        digest = sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
        stream.seek(0)
        with warnings.catch_warnings():
            warnings.simplefilter("error", UserWarning)
            f = FlowData(stream)
    if f.text["mode"].upper() != "L" or f.data_type.upper() not in ("F", "D", "I"):
        raise AnalysisError("仅支持列表模式的 F、D、I 数据")
    if f.channel_count < 1 or f.event_count < 0 or len(f.events) != f.channel_count * f.event_count:
        raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
    channels = _channels(f)
    time_value = f.text.get("timestep", "").strip()
    step = float(time_value) if time_value else None
    if step is not None and (not np.isfinite(step) or step <= 0):
        raise AnalysisError("$TIMESTEP 必须为正数")
    raw = event_matrix(f, False)
    needs_scaling = (step is not None and f.time_index is not None) or any(
        c.gain not in (0, 1) or c.amplification[0] > 0 for c in channels
    )
    acquired = event_matrix(f, True) if needs_scaling else raw
    raw.setflags(write=False)
    acquired.setflags(write=False)
    spill = {k: f.text[k] for k in ("spillover", "spill") if k in f.text}
    return Sample(path.name, digest.hexdigest(), f.version, channels, step, spill, raw, acquired)


def read_sample(path):
    path = Path(path)
    try:
        return _read(path)
    except MultipleDataSetsError as exc:
        raise AnalysisError(f"{path.name} 含多个数据集，暂不支持") from exc
    except FCSParsingError as exc:
        if "off by 1" in str(exc):
            raise AnalysisError(f"{path.name} 数据区结束位置偏差 1 字节，请核对原件或重新导出") from exc
        raise AnalysisError(f"{path.name} FCS 解析失败，{exc}") from exc
    except (FlowIOException, ValueError, KeyError, IndexError, TypeError, OSError, EOFError, re.error,
            OverflowError, ZeroDivisionError, NotImplementedError, UserWarning, struct.error) as exc:
        raise AnalysisError(f"{path.name} 读取失败，{exc or '文件被截断'}") from exc


@dataclass(frozen=True)
class Panel:
    """Order follows the first input. A permutation maps it to each source."""
    samples: tuple[Sample, ...]
    columns: tuple[tuple[int, ...], ...]

    @property
    def detectors(self):
        return self.samples[0].detectors

    def select(self, masks=None):
        """Return aligned raw values and a sample-slot / original-row map."""
        if masks is not None and set(masks) != {s.id for s in self.samples}:
            raise AnalysisError("筛选掩码的样本与面板不一致")
        values, keys = [], []
        for slot, (s, columns) in enumerate(zip(self.samples, self.columns)):
            if masks is None:
                rows = np.arange(len(s.raw))
            else:
                mask = np.asarray(masks[s.id])
                if mask.dtype != np.bool_ or mask.shape != (len(s.raw),):
                    raise AnalysisError(f"{s.name} 的筛选掩码无效")
                rows = np.flatnonzero(mask)
            values.append(s.raw[np.ix_(rows, columns)])
            keys.append(np.column_stack((np.full(len(rows), slot, dtype=np.int64), rows)))
        return np.concatenate(values), np.concatenate(keys)


def align(samples):
    samples = tuple(samples)
    if not samples:
        raise AnalysisError("至少需要一份样本")
    reference = samples[0]
    expected = dict(zip(reference.detectors, reference.channels))
    seen, orders, conflicts = {}, [], []
    for s in samples:
        if s.id in seen:
            raise AnalysisError(f"{s.name} 与 {seen[s.id]} 为重复样本，请勿重复计数")
        seen[s.id] = s.name
        actual = dict(zip(s.detectors, s.channels))
        markers = {}
        for c in s.channels:
            key = c.marker.casefold()
            if key and key in markers and len(samples) > 1:
                conflicts.append(f"{s.name} 标记物 {c.marker} 重名，列 {markers[key]} 和 {c.number}")
            markers[key] = c.number
        for name, ref in expected.items():
            c = actual.get(name)
            if c is None:
                conflicts.append(f"{s.name} 缺少 {name}（{reference.name} 第 {ref.number} 列）")
            elif (c.marker, c.unit) != (ref.marker, ref.unit):
                conflicts.append(f"{s.name} 第 {c.number} 列 {name} 标记物或单位不一致 "
                                 f"{(c.marker, c.unit)}，参考为 {(ref.marker, ref.unit)}")
            elif c.role == "time" and (s.timestep is None) != (reference.timestep is None):
                conflicts.append(f"{s.name} 第 {c.number} 列 {name} 时间单位不明确")
        for name in actual.keys() - expected.keys():
            conflicts.append(f"{s.name} 多出第 {actual[name].number} 列 {name}")
        orders.append(tuple(actual[name].number - 1 for name in expected if name in actual))
    if conflicts:
        raise AnalysisError("面板冲突，未合并\n" + "\n".join(conflicts))
    return Panel(samples, tuple(orders))

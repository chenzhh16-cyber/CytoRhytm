"""FCS 2.0 and 3.2 list-mode decoding. Keep the 3.0/3.1 FlowIO path separate."""
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
import re

import numpy as np
from flowio.exceptions import MultipleDataSetsError

from .fcs import AnalysisError, _hash_bytes


def _keywords(stream, start, end):
    stream.seek(start)
    data = stream.read(end - start + 1)
    if len(data) != end - start + 1 or len(data) < 3:
        raise AnalysisError("FCS TEXT 不完整")
    sep = data[:1]
    # Values can start or end with an escaped delimiter. Consume the key
    # first so even three adjacent delimiters have a unique interpretation.
    result = {}
    pos = 1
    while pos < len(data):
        key_end = data.find(sep, pos)
        if key_end <= pos:
            raise AnalysisError("FCS TEXT 关键字不完整")
        name = data[pos:key_end].decode("latin1").strip().removeprefix("$").lower()
        start = pos = key_end + 1
        while True:
            stop = data.find(sep, pos)
            if stop < 0:
                raise AnalysisError("FCS TEXT 缺少结束分隔符")
            pos = stop + 1
            if not data.startswith(sep, pos):
                break
            pos += 1
        v = data[start:stop].replace(sep + sep, sep)
        try:
            value = v.decode('utf8')
        except UnicodeDecodeError:
            value = v.decode('latin1')
        if not name or (name in result and result[name] != value):
            raise AnalysisError(f"FCS TEXT 关键字为空或冲突 {name}")
        result[name] = value
    return result


def _segments(stream, header, size, legacy):
    first, last, start, end = (int(header[i:i+8]) for i in (10, 18, 26, 34))
    if not 58 <= first < last < size:
        raise AnalysisError("FCS TEXT 位置无效")
    text = _keywords(stream, first, last)
    if not legacy:
        # For a large DATA segment both eight-digit fields can be zero.
        bounds = int(text["begindata"]), int(text["enddata"])
        if (start, end) != bounds and not (start == end == 0 and bounds[1] > 99999999):
            raise AnalysisError("FCS HEADER 与 TEXT 数据区位置不一致")
        start, end = bounds
    elif any(k in text and int(text[k]) != offset for k, offset in
             (("begindata", start), ("enddata", end))):
        raise AnalysisError("FCS HEADER 与 TEXT 数据区位置不一致")
    if not last < start <= end < size:
        raise AnalysisError("FCS 数据区位置无效或文件被截断")
    if not legacy:
        a, b = int(text.get("beginstext", 0)), int(text.get("endstext", 0))
        if a or b:
            if not (last < a < b < size and (b < start or a > end)):
                raise AnalysisError("FCS 补充 TEXT 位置无效")
            for k, v in _keywords(stream, a, b).items():
                if k in text and text[k] != v:
                    raise AnalysisError(f"FCS 补充 TEXT 关键字冲突 {k}")
                text[k] = v
    if int(text.get("nextdata", 0)):
        raise MultipleDataSetsError("multiple data sets")
    if any(k in text for k in ("compr", "compress", "compression")):
        raise AnalysisError("不支持压缩的 FCS 数据区")
    return text, start, end


def _field(text, i, kind, order):
    bits = int(text[f"p{i}b"])
    if kind == "I" and bits in (8, 16, 32, 64):
        # Ignore unused high bits, rounding a non-power-of-two range up.
        # Decode the range exactly even for an unsigned 64-bit measurement.
        try:
            limit = Decimal(text[f"p{i}r"])
        except InvalidOperation as exc:
            raise AnalysisError(f"$P{i}R 无效") from exc
        if not limit.is_finite() or limit <= 0 or limit != limit.to_integral_value():
            raise AnalysisError(f"$P{i}R 与整数位宽不符")
        # FACSDiscover stores a multi-word field (e.g. Regions0..3) as
        # separate unsigned measurements, each declaring the entire range.
        valid_bits = bits if limit >= 1 << bits else (int(limit) - 1).bit_length()
        mask = (1 << valid_bits) - 1
        return order + "u" + str(bits // 8), mask
    if (kind, bits) in (("F", 32), ("D", 64)):
        return order + "f" + str(bits // 8), None
    raise AnalysisError(f"不支持的 FCS 通道类型或位宽 $P{i}B={bits}, {kind}")


@dataclass
class Source:
    version: str
    file_size: int
    text: dict
    channels: dict
    time_index: int | None
    event_count: int
    start: int
    record: np.dtype
    masks: list
    float_layout: tuple | None
    review: str | None

    @property
    def channel_count(self):
        return len(self.channels)

    @property
    def pnn_labels(self):
        return [ch["pnn"] for ch in self.channels.values()]

    def blocks(self, stream, digest):
        """Packed records can be unaligned, including adjacent F32 and U32."""
        stream.seek(0)
        _hash_bytes(stream, digest, self.start)
        rows = max(1, (4 << 20) // (8 * self.channel_count))
        for first in range(0, self.event_count, rows):
            n = min(rows, self.event_count - first)
            data = stream.read(n * self.record.itemsize)
            if len(data) != n * self.record.itemsize:
                raise EOFError()
            digest.update(data)
            records = np.frombuffer(data, self.record)
            result = np.empty((n, self.channel_count), dtype=float)
            for i, mask in enumerate(self.masks):
                values = records[self.record.names[i]]
                if mask is not None:
                    values = values & mask
                    if values.itemsize == 8 and np.any(values > 2**53):
                        raise AnalysisError("FCS 整数超出可精确分析范围")
                result[:, i] = values
            yield result
        _hash_bytes(stream, digest, self.file_size - stream.tell())


def parse(stream, header, size):
    version = header[3:6].decode()
    legacy = version == "2.0"
    text, start, end = _segments(stream, header, size, legacy)
    default = text["datatype"].strip().upper()
    mode = text.get("mode", "" if legacy else "L").strip().upper()
    if mode != "L" or default not in ("F", "D", "I"):
        raise AnalysisError("仅支持列表模式的 F、D、I 数据")
    order = {"1,2,3,4": "<", "4,3,2,1": ">", "1,2": "<", "2,1": ">"}.get(
        text["byteord"].replace(" ", ""))
    if not order:
        raise AnalysisError("FCS $BYTEORD 字节序无效")
    count = int(text["par"])
    if count < 1 or count != sum(bool(re.fullmatch(r"p\d+n", k)) for k in text):
        raise AnalysisError("通道编号与 $PAR 不符，请检查 $PnN")
    for key in text:
        override = re.fullmatch(r"p(\d+)datatype", key)
        if override and (legacy or not 1 <= int(override[1]) <= count or
                         key != f"p{int(override[1])}datatype"):
            raise AnalysisError(f"FCS 通道类型无效 {key}")
    channels, fields, masks = {}, [], []
    time_index = None
    review = "legacy" if legacy and any(re.fullmatch(r"dfc\d+to\d+|comp", k) for k in text) else None
    for i in range(1, count + 1):
        p = f"p{i}"
        kind = text.get(p + "datatype", default).strip().upper()
        dtype, mask = _field(text, i, kind, order)
        fields.append((p, dtype))
        masks.append(mask)
        name = text[p + "n"].strip()
        marker = text.get(p + "s", "").strip()
        if not legacy and not marker:
            marker = text.get(p + "analyte", "")
        missing_scale = legacy and p + "e" not in text and kind == "I" and name.lower() != "time"
        decades, zero = map(float, text.get(p + "e", "0,0").split(","))
        gain = float(text.get(p + "g", 1))
        if decades < 0 or zero < 0 or gain <= 0 or not np.isfinite(gain):
            raise AnalysisError(f"第 {i} 列采集参数无效")
        if not legacy and kind != "I":
            # FCS 3.2 floating measurements already contain scale values.
            if (decades, zero) != (0, 0):
                raise AnalysisError(f"浮点通道 $P{i}E 必须为 0,0")
            gain = 1.
        if missing_scale:
            # Retain channel values without inferring logarithmic amplification.
            review = "unscaled"
            gain = 1.
        if name.lower() == "time":
            time_index = i - 1
            gain = 1.
        if decades > 0 and zero == 0:
            zero = 1.
        channels[i] = dict(pnn=name, pns=marker, pne=(decades, zero), png=gain, pnr=float(text[p + "r"]))
    record = np.dtype(fields)
    length = end - start + 1
    total = length // record.itemsize if legacy and "tot" not in text else int(text["tot"])
    if total <= 0 or total * record.itemsize != length:
        raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
    layout = (start, np.dtype(order + "f4")) if all(dt == order + "f4" for _, dt in fields) else None
    return Source(version, size, text, channels, time_index, total, start, record, masks, layout, review)

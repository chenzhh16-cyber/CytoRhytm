"""Read-only FCS ingestion. Source columns are one-based, event rows zero-based."""
from __future__ import annotations

from collections import OrderedDict, deque
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from hashlib import sha256
from pathlib import Path
from typing import Callable
import re
from contextlib import nullcontext
from threading import Lock
import os
import mmap
import sys
import shutil
import tempfile
import struct
import warnings
import weakref
from uuid import uuid4

from flowio import FlowData
from flowio.exceptions import FCSParsingError, FlowIOException, MultipleDataSetsError
import numpy as np

from .cache import ram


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
    raw: np.ndarray | ColumnMatrix = field(repr=False)
    acquired: np.ndarray | ColumnMatrix = field(repr=False)
    # Retain only the processing hint, not arbitrary FCS metadata.
    processing_hint: str | None = None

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


# Snapshot DATA rather than mapping a mutable original that can be truncated.
MAP_BYTES = 32 << 20
LAZY_BYTES = 8 << 20


def backing_store(size, *, snapshot=None):
    if size < MAP_BYTES:
        return None
    try:
        path = snapshot.directory if snapshot else tempfile.gettempdir()
        if shutil.disk_usage(path).free > size + (2 << 30):
            if snapshot:
                return snapshot.create()
            return tempfile.TemporaryFile(dir=path)
    except OSError:
        if snapshot:
            return backing_store(size)
    return None


def mapped_array(stream, shape, *, order="C", access=mmap.ACCESS_READ, dtype=np.float64, offset=0):
    stream.flush()
    view = mmap.mmap(stream.fileno(), 0, access=access)
    return np.ndarray(shape, dtype=dtype, buffer=view, order=order, offset=offset)


def _identity(st):
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _clone_file(stream, path):
    """APFS copy-on-write from the open descriptor. Never map the user's file."""
    if sys.platform != "darwin":
        return False
    import ctypes as ct
    try:
        clone = ct.CDLL(None).fclonefileat
        clone.argtypes = (ct.c_int, ct.c_int, ct.c_char_p, ct.c_uint32)
        fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            # CLONE_NOOWNERCOPY keeps the private clone owned by this user.
            return clone(stream.fileno(), fd, os.fsencode(path.name), 0x0002) == 0
        finally:
            os.close(fd)
    except (AttributeError, OSError):
        return False


class _WorkspaceColumns:
    """Share a validated event-major snapshot with this workspace's workers."""
    def __init__(self, directory, path, before, expected):
        self.directory = directory
        self.identity = "events-v1", str(path), _identity(before)
        self.file_size = before.st_size
        self.expected = expected
        self.path = None
        self.hit = False
        self.reader = None
        self.offset = 0

    def _index(self, fingerprint):
        # Same source identity as Session.loaded_samples, plus the project's SHA.
        key = sha256(repr((self.identity, fingerprint)).encode()).hexdigest()
        return self.directory / (key + ".columns")

    def load(self, shape, dtype, start):
        if not self.expected:
            return None
        try:
            with self._index(self.expected).open("rb") as index:
                record = index.read(257)
            if not re.fullmatch(rb"[0-9a-f]{32} [0-9a-f]{64}", record):
                return None
            token, signature = record.decode().split()
            with (self.directory / (token + ".f32")).open("rb") as stream:
                st = os.fstat(stream.fileno())
                if (st.st_size not in (self.file_size, shape[0] * shape[1] * dtype.itemsize) or
                        self._signature(st, self.expected) != signature):
                    return None
                offset = start if st.st_size == self.file_size else 0
                source = mapped_array(stream, shape, dtype=dtype, offset=offset)
                self.reader = SnapshotReader(Path(stream.name), _identity(st), offset, self.expected)
                self.hit = True
                return source
        except (OSError, ValueError):
            return None

    def _signature(self, st, fingerprint):
        return sha256(repr((self.identity, fingerprint, _identity(st))).encode()).hexdigest()

    def clone(self, stream, shape, dtype, start):
        path = self.directory / (uuid4().hex + ".f32")
        if not _clone_file(stream, path):
            return None
        try:
            path.chmod(0o400)
            with path.open("rb") as copy:
                if os.fstat(copy.fileno()).st_size != self.file_size:
                    raise ValueError("incomplete snapshot")
                source = mapped_array(copy, shape, dtype=dtype, offset=start)
        except (OSError, ValueError):
            path.unlink(missing_ok=True)
            return None
        self.path = path
        self.cleanup = weakref.finalize(self, path.unlink, missing_ok=True)
        return source

    def create(self):
        path = self.directory / (uuid4().hex + ".f32")
        stream = os.fdopen(os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600), "w+b")
        self.path = path
        self.cleanup = weakref.finalize(self, path.unlink, missing_ok=True)
        return stream

    def publish(self, source, fingerprint):
        if self.path is None:
            return
        # A reader with an open map remains valid after the owner closes.
        # Never rewrite a published DATA file, even during concurrent imports.
        weakref.finalize(source, self.path.unlink, missing_ok=True)
        self.cleanup.detach()
        temp = self.path.with_suffix(".pending")
        try:
            self.path.chmod(0o400)
            st = self.path.stat()
            signature = self._signature(st, fingerprint)
            temp.write_text(self.path.stem + " " + signature, encoding="ascii")
            temp.replace(self._index(fingerprint))
            self.reader = SnapshotReader(self.path, _identity(st), self.offset, fingerprint)
        except OSError:
            try:
                temp.unlink(missing_ok=True)
            except OSError:
                pass


@dataclass(frozen=True)
class SnapshotReader:
    """Borrow the exact private snapshot for one scan. Never reopen the user's FCS."""
    path: Path
    identity: tuple
    offset: int
    fingerprint: str

    def check(self, stream):
        current = _identity(os.fstat(stream.fileno()))
        if current[:4] != self.identity[:4]:
            raise OSError("snapshot changed")
        if current != self.identity:
            # APFS can update ctime after publication. Only a complete clone
            # can be checked against the FCS digest during the same scan.
            if not self.offset:
                raise OSError("snapshot metadata changed")
            return True
        return False


# FlowIO 1.4 closes its input. Share the open file description, then rewind
# our handle. Serialize the process-wide warning filter, not the DATA scan.
_flow_lock = Lock()


def _flow(stream, only_text):
    with _flow_lock, warnings.catch_warnings(), os.fdopen(os.dup(stream.fileno()), "rb") as source:
        warnings.simplefilter("error", UserWarning)
        return FlowData(source, only_text=only_text)


def _scaled(col, channel, step):
    """Apply FlowIO's operations in order, in place on a private float64 copy."""
    if step is not None:
        col *= step
    decades, log0 = channel.amplification
    if decades > 0:
        col[:] = (10 ** (decades * col / channel.value_range)) * log0
    if channel.gain not in (0, 1):
        col /= channel.gain
    if not np.isfinite(col).all():
        raise AnalysisError("数据存在非有限数值，未删除或替换任何事件")
    return col


def channel_bounds(data):
    """Reduce across rows in cache-sized groups without decoding whole columns."""
    if isinstance(data, ColumnMatrix):
        if data.bounds is not None:
            return data.bounds
        bounds = channel_bounds(data._source)
        return data._decode(bounds, range(data.shape[1]))
    if not data.flags.c_contiguous or len(data) < 256:
        return np.stack((data.min(axis=0), data.max(axis=0)))
    # Keep the inner reduction wide even on panels with only a few markers.
    group = max(1, 4096 // data.shape[1])
    stop = len(data) // group * group
    if not stop:
        return np.stack((data.min(axis=0), data.max(axis=0)))
    blocks = data[:stop].reshape(-1, group, data.shape[1])
    lo, hi = blocks.min(axis=0).min(axis=0), blocks.max(axis=0).max(axis=0)
    if stop < len(data):
        lo = np.minimum(lo, data[stop:].min(axis=0))
        hi = np.maximum(hi, data[stop:].max(axis=0))
    return np.stack((lo, hi))


@dataclass(frozen=True)
class PanelPreload:
    """Read the plotted axes and viewport rows during the original DATA scan."""
    axes: tuple[str, str]
    panel_bytes: int
    probe_rows: Callable[[int], slice | np.ndarray]
    probe_budget: int
    primary: bool = False


class ColumnMatrix(np.lib.mixins.NDArrayOperatorsMixin):
    """Read-only float64 facade over a validated float32 snapshot."""
    dtype = np.dtype(np.float64)
    itemsize = dtype.itemsize
    ndim = 2

    def __init__(self, source, scales, cached=None):
        self._source = source
        self._marker_source = source
        self.base = source.base
        self._scales = scales
        self.shape = source.shape
        self.size = source.size
        self.nbytes = self.size * self.dtype.itemsize
        self.flags = source.flags
        self._columns = OrderedDict(cached or ())
        self.snapshot = None
        self.display_columns = weakref.WeakValueDictionary()
        # Charge the compact axes only once, even if raw and acquired share
        # them. Keep the reservation if the decoder later evicts its copy.
        self.preload_bytes = sum(c.nbytes for c in self._columns.values() if c.dtype == np.float32)
        self.probe = self.bounds = None
        self.axis_samples = {}
        # Session.ColumnCache already budgets decoded axes across all tubes.
        # Don't also pin up to 128 MiB per sample on an 8 GiB machine.
        column_bytes = max(1, len(source) * self.itemsize)
        self._cache_limit = ((8 << 20) // column_bytes if ram() <= 8 << 30
                             else max(2, (128 << 20) // column_bytes))
        self._lock = Lock()

    def __len__(self):
        return len(self._source)

    def unscaled_column(self, i):
        """Lossless storage view only when decoding would just widen float32."""
        if i not in self._scales and self._source.dtype.kind == "f" and self._source.itemsize == 4:
            return self._marker_source[:, i]
        return None

    def unscaled_rows(self, columns):
        """Borrow row-major storage only for channels that need no decoding."""
        if (self._marker_source is self._source and self._source.flags.c_contiguous
                and not self._source.flags.writeable
                and all(self.unscaled_column(i) is not None for i in columns)):
            return self._source
        return None

    def trim_decoded(self, *, keep_markers=False):
        # Compact panel axes are the tube-switch fast path. Drop the optional
        # transposed marker store and decoded float64 columns only.
        with self._lock:
            if not keep_markers:
                self._marker_source = self._source
            for i in list(self._columns):
                if self._columns[i].dtype == np.float64:
                    del self._columns[i]

    def prepare_markers(self):
        """Build a reusable column view only for a multi-marker analysis."""
        source = self._source
        if self._marker_source.flags.f_contiguous:
            return
        store = backing_store(source.nbytes)
        if store is None:
            return
        try:
            with store:
                rows = max(1, (4 << 20) // (source.shape[1] * source.itemsize))
                writer = _ChannelWriter(store, source.shape, source.dtype, rows)
                for first in range(0, len(source), rows):
                    writer.append(first, source[first:first + rows])
                self._marker_source = mapped_array(store, source.shape, dtype=source.dtype, order="F")
        except OSError:
            # A full temp volume must not invalidate the original snapshot.
            return

    def _column(self, i, rows):
        if not -self.shape[1] <= i < self.shape[1]:
            raise IndexError("column index out of bounds")
        i %= self.shape[1]
        full = isinstance(rows, slice) and rows == slice(None)
        with self._lock:
            cached = self._columns.get(i)
            if cached is not None:
                self._columns.move_to_end(i)
            else:
                entry = self.display_columns.get(i)
                if entry is not None:
                    cached = entry.current()
        if cached is not None:
            selected = cached if full else cached[rows]
            if cached.dtype == np.float64:
                return selected
            # Panel preloads retain the original float32 bits. Widen before
            # any geometry or arithmetic, just like the uncached path.
            values = selected.astype(float)
            if full:
                values.setflags(write=False)
            return values
        # Subset gates, UMAP and initial_scale need only the requested rows.
        col = self._marker_source[:, i][rows]
        values = np.asarray(col, dtype=float, order="C")
        if i in self._scales:
            _scaled(values.reshape(-1), *self._scales[i])
        if values.ndim == 0:
            return values[()]
        if isinstance(rows, slice):
            values.setflags(write=False)
        if full and self._cache_limit:
            # Compute outside the lock so independent axis workers can overlap.
            with self._lock:
                values = self._columns.setdefault(i, values)
                while len(self._columns) > self._cache_limit:
                    self._columns.popitem(last=False)
        return values

    def __getitem__(self, key):
        if isinstance(key, (slice, list, np.ndarray)):
            key = (key, slice(None))
        if isinstance(key, tuple) and len(key) == 2:
            rows, cols = key
            if rows is Ellipsis:
                rows = slice(None)
            if (isinstance(cols, (int, np.integer)) and not isinstance(cols, (bool, np.bool_))
                    and rows is not None):
                return self._column(int(cols), rows)
            # Ordinary slices, row selections and np.ix_ keep a channel axis.
            # Gather in float32 first so a small selection stays small.
            if isinstance(cols, slice) or (isinstance(rows, slice) and isinstance(cols, (list, tuple, np.ndarray))):
                selected = self._source[rows, cols]
                if selected.ndim == 2:
                    indices = np.arange(self.shape[1])[cols if not isinstance(cols, tuple) else list(cols)]
                    result = self._decode(selected, indices)
                    if not selected.flags.writeable:
                        result.setflags(write=False)
                    return result
            if (isinstance(rows, np.ndarray) and isinstance(cols, np.ndarray)
                    and rows.ndim == cols.ndim == 2 and rows.shape[1] == cols.shape[0] == 1
                    and rows.dtype.kind in "iu" and cols.dtype.kind in "iu"):
                return self._decode(self._source[key], cols[0])
        # Preserve NumPy's broadcasting and advanced-index semantics.
        return np.asarray(self)[key]

    def _decode(self, selected, indices, order="C"):
        out = selected.astype(float, order=order)
        for j, i in enumerate(indices):
            scale = self._scales.get(int(i) % self.shape[1])
            if scale is not None:
                _scaled(out[:, j], *scale)
        return out

    def copy(self, order="C"):
        return self._decode(self._source, range(self.shape[1]), order)

    def __array__(self, dtype=None, copy=None):
        if copy is False:
            raise ValueError("float64 decoding requires a copy")
        out = self.copy()
        out.setflags(write=False)
        return np.asarray(out, dtype=dtype)

    def __array_ufunc__(self, ufunc, method, *inputs, **kwargs):
        if any(isinstance(out, ColumnMatrix) for out in kwargs.get("out", ())):
            raise ValueError("output array is read-only")
        arrays = (np.asarray(a) if isinstance(a, ColumnMatrix) else a for a in inputs)
        return getattr(ufunc, method)(*arrays, **kwargs)

    def __getattr__(self, name):
        if name.startswith("_"):
            raise AttributeError(name)
        return getattr(np.asarray(self), name)


def _float_layout(f):
    start = int(f.text["begindata"])
    stop = int(f.text["enddata"])
    order = {"1,2,3,4": "<", "4,3,2,1": ">"}.get(f.text["byteord"])
    if (f.data_type.upper() == "F" and order and f.event_count > 0
            and start > f.header["text_stop"] and stop < f.file_size
            and stop - start + 1 == f.event_count * f.channel_count * 4
            and not any(k in f.text for k in ("compr", "compress", "compression"))
            and all(f.text.get(f"p{i}b", "").strip() == "32" for i in f.channels)):
        return start, np.dtype(order + "f4")


def _hash_bytes(stream, digest, count):
    while count:
        block = stream.read(min(count, 1 << 20))
        if not block:
            raise EOFError()
        digest.update(block)
        count -= len(block)


class _ChannelWriter:
    """Transpose bounded chunks and flush long consecutive runs per channel."""
    def __init__(self, store, shape, dtype, rows):
        self.store = store
        self.events, channels = shape
        self.tile = np.empty((channels, min(8 * rows, self.events)), dtype=dtype)

    def append(self, first, block):
        capacity = self.tile.shape[1]
        offset = first % capacity
        stop = offset + len(block)
        self.tile[:, offset:stop] = block.T
        if stop == capacity or first + len(block) == self.events:
            for j, column in enumerate(self.tile[:, :stop]):
                self.store.seek((j * self.events + first - offset) * self.tile.itemsize)
                self.store.write(memoryview(column).cast("B"))


def _lazy_matrices(stream, f, layout, scales, digest, preload, snapshot):
    start, dtype = layout
    shape = f.event_count, f.channel_count
    width = 4 * f.channel_count
    size = width * f.event_count
    if snapshot:
        source = snapshot.load(shape, dtype, start)
        if source is not None:
            raw = ColumnMatrix(source, {})
            return raw, ColumnMatrix(source, scales) if scales else raw
    rows = max(1, (4 << 20) // width)
    # Bound each linear operation by sqrt(DBL_MAX / FLT_MAX). Validate
    # nonlinear or potentially overflowing columns even if never requested.
    limit = np.sqrt(np.finfo(float).max / float(np.finfo(np.float32).max))
    check = {i: (c, step) for i, (c, step) in scales.items()
             if c.amplification[0] > 0 or (step or 1) >= limit or abs(c.gain or 1) <= 1 / limit}
    panel = isinstance(preload, PanelPreload)
    axes = preload.axes if panel else preload
    probe = bounds = None
    axis_samples = {}
    if panel:
        # Bound the two hot columns across the panel, including incremental
        # imports. Never materialize an entire transformed channel here.
        # On small Macs borrow up to half the decoded-column cache. The
        # session deducts only the bytes actually loaded from that cache.
        memory = ram()
        limit = 3 * memory // 32 if memory <= 8 << 30 else memory // 16
        if not preload.primary and preload.panel_bytes * len(axes) > limit * f.channel_count:
            axes = ()
        indices = preload.probe_rows(f.event_count)
        if not isinstance(indices, slice):
            if f.channel_count * len(indices) * 8 <= preload.probe_budget:
                probe = np.empty((len(indices), f.channel_count), dtype=dtype)
            elif len(preload.axes) * len(indices) * 8 <= preload.probe_budget:
                axis_samples = {i: np.empty(len(indices), dtype=dtype)
                                for i, name in enumerate(f.pnn_labels) if name in preload.axes}
    compact = panel and not preload.primary
    cached = {i: np.empty(f.event_count, dtype=np.float32 if compact else float)
              for i, name in enumerate(f.pnn_labels) if name in axes and i not in scales}
    stream.seek(0)
    _hash_bytes(stream, digest, start)
    # Keep the original layout on import. Validate and hash the original
    # sequentially, without faulting the entire private clone into memory.
    clone = snapshot.clone(stream, shape, dtype, start) if snapshot and size >= MAP_BYTES else None
    store = (backing_store(size, snapshot=snapshot)
             if clone is None and (snapshot or size > ram() // 16) else None)
    with store or nullcontext(), ThreadPoolExecutor(1, thread_name_prefix="sha256") as pool:
        buffer = memoryview(mmap.mmap(-1, size)) if store is None and clone is None else None
        pending = deque()
        for first in range(0, f.event_count, rows):
            n = min(rows, f.event_count - first)
            if buffer is not None:
                block = buffer[first * width:(first + n) * width]
                if stream.readinto(block) != len(block):
                    raise EOFError()
            else:
                block = stream.read(n * width)
                if len(block) != n * width:
                    raise EOFError()
            # One worker preserves byte order. Keep a bounded read-ahead
            # window so short read stalls don't starve the hash.
            pending.append(pool.submit(digest.update, block))
            if len(pending) >= 8:
                pending.popleft().result()
            events = np.frombuffer(block, dtype).reshape(n, f.channel_count)
            if not np.isfinite(events).all():
                raise AnalysisError("数据存在非有限数值，未删除或替换任何事件")
            if store is not None:
                store.write(block)
            for i, rule in check.items():
                _scaled(events[:, i].astype(float), *rule)
            for i, col in cached.items():
                col[first:first+n] = events[:, i]
            if probe is not None or axis_samples:
                lo, hi = indices.searchsorted([first, first+n])
                positions = indices[lo:hi] - first
                if probe is not None:
                    probe[lo:hi] = events[positions]
                for i, col in axis_samples.items():
                    col[lo:hi] = events[positions, i]
            # Extrema are tiny. Preserve them even when the viewport sample
            # budget is exhausted, avoiding a later scan of the whole panel.
            if panel and not isinstance(indices, slice):
                edges = channel_bounds(events)
                if bounds is None:
                    bounds = edges
                else:
                    np.minimum(bounds[0], edges[0], out=bounds[0])
                    np.maximum(bounds[1], edges[1], out=bounds[1])
        for task in pending:
            task.result()
        _hash_bytes(stream, digest, f.file_size - start - size)
        if clone is not None:
            source = clone
            snapshot.offset = start
        elif store is not None:
            source = mapped_array(store, shape, dtype=dtype)
        else:
            # frombuffer retains the read-only export of the private map.
            source = np.frombuffer(buffer.toreadonly(), dtype).reshape(shape)
    for col in cached.values():
        col.setflags(write=False)
    raw = ColumnMatrix(source, {}, cached)
    acquired = ColumnMatrix(source, scales, cached) if scales else raw
    if probe is not None:
        acquired.probe = acquired._decode(probe, range(f.channel_count))
        acquired.probe.setflags(write=False)
    for i, col in axis_samples.items():
        decoded = acquired._decode(col[:, None], [i])[:, 0]
        decoded.setflags(write=False)
        acquired.axis_samples[i] = decoded
    if bounds is not None:
        acquired.bounds = acquired._decode(bounds, range(f.channel_count))
        acquired.bounds.setflags(write=False)
    return raw, acquired


def _blocks(stream, f, digest, layout):
    """Small float32 panels and FlowIO's eager fallback for other layouts."""
    rows = max(1, (4 << 20) // (8 * f.channel_count))
    if layout is None:
        if f.version in ("2.0", "3.2"):
            yield from f.blocks(stream, digest)
            return
        f = _flow(stream, False)
        if len(f.events) != f.channel_count * f.event_count:
            raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
        stream.seek(0)
        _hash_bytes(stream, digest, f.file_size)
        for i in range(0, len(f.events), rows * f.channel_count):
            yield np.asarray(f.events[i:i + rows * f.channel_count], dtype=float).reshape(-1, f.channel_count)
        return
    start, dtype = layout
    width = 4 * f.channel_count
    stream.seek(0)
    _hash_bytes(stream, digest, start)
    for first in range(0, f.event_count, rows):
        n = min(rows, f.event_count - first)
        block = stream.read(n * width)
        if len(block) != n * width:
            raise EOFError()
        digest.update(block)
        yield np.frombuffer(block, dtype=dtype).reshape(n, f.channel_count)
    for block in iter(lambda: stream.read(1 << 20), b""):
        digest.update(block)


def event_matrices(stream, f, channels, step, digest, preload=(), snapshot=None):
    shape = (f.event_count, f.channel_count)
    changed = [i for i, c in enumerate(channels) if c.gain not in (0, 1) or
               c.amplification[0] > 0 or (i == f.time_index and step not in (None, 1))]
    size = f.event_count * f.channel_count * 8
    if size > f.file_size * 8:
        raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
    layout = f.float_layout if f.version in ("2.0", "3.2") else _float_layout(f)
    if layout is not None and size // 2 >= LAZY_BYTES:
        scales = {i: (channels[i], step if i == f.time_index else None) for i in changed}
        return _lazy_matrices(stream, f, layout, scales, digest, preload, snapshot)
    # A column-major snapshot keeps private copy-on-write pages confined to
    # scaled columns. Never map the source, or write a second acquired file.
    with backing_store(size) or nullcontext() as store:
        if store is None:
            raw = np.empty(shape, dtype=float)
        first = 0
        for block in _blocks(stream, f, digest, layout):
            if not np.isfinite(block).all():
                raise AnalysisError("数据存在非有限数值，未删除或替换任何事件")
            if store is None:
                raw[first:first+len(block)] = block
            elif changed:
                columns = np.ascontiguousarray(block.T, dtype=float)
                for j, col in enumerate(columns):
                    store.seek((j * f.event_count + first) * 8)
                    store.write(memoryview(col).cast("B"))
            else:
                store.write(memoryview(np.asarray(block, dtype=float)).cast("B"))
            first += len(block)
        if first != f.event_count:
            raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
        if store is not None:
            raw = mapped_array(store, shape, order="F" if changed else "C")
        raw.setflags(write=False)
        if not changed:
            return raw, raw
        acquired = (mapped_array(store, shape, order="F", access=mmap.ACCESS_COPY)
                    if store is not None else raw.copy())
    # Same operation order and float64 intermediates as FlowIO.as_array(True).
    for i in changed:
        _scaled(acquired[:, i], channels[i], step if i == f.time_index else None)
    acquired.setflags(write=False)
    return raw, acquired


def freeze_correction(data):
    # Already a view of the acquisition snapshot for unmixed panels.
    if data.dtype == np.float64 and data.flags.c_contiguous and data.flags.owndata:
        store = backing_store(data.nbytes)
        if store is not None:
            with store:
                store.write(memoryview(data).cast("B"))
                return mapped_array(store, data.shape)
    return data


def _processing_hint(filename, text, channels):
    """Veto automatic compensation before examining a possibly stale SPILL."""
    def key(value):
        return re.sub(r"[^a-z0-9]", "", value.casefold())

    flags = {key(k): v.strip().casefold() for k, v in text.items()}
    yes, no = {"1", "true", "yes", "on"}, {"0", "false", "no", "off"}
    if any(flags.get(k) in yes for k in ("unmixed", "isunmixed", "unmixingapplied",
                                          "spectrallyunmixed", "spectralunmixingapplied",
                                          "compensated", "iscompensated", "compensationapplied")):
        return "processed"
    labels = [filename, text.get("fil", ""), text.get("smno", ""), flags.get("samplename", ""),
              flags.get("datatype", ""), flags.get("processing", ""), flags.get("exporttype", "")]
    if any(re.search(r"(?i)(?<![a-z])(?:unmixed|compensated)(?![a-z])|已解混|已补偿", s) for s in labels):
        return "processed"
    if any(re.match(r"(?i)^(?:comp(?:ensated)?|unmixed)[- _]", s)
           for c in channels for s in (c.detector, c.marker)):
        return "processed"
    if flags.get("applycompensation") in no:
        return "disabled"
    # Spectral exports can retain a square residual matrix alongside unmixed
    # events. An instrument name alone is a reason for review, not proof.
    instrument = " ".join(flags.get(k, "") for k in ("cyt", "cytometer", "sys", "software", "creator"))
    if (re.search(r"aurora|spectroflo|cytek|northern lights|facsdiscover|id7000|sa3800|spectral", instrument)
            or any(("unmix" in k or k in ("spectral", "spectralmatrix")) and v and v not in no
                   for k, v in flags.items())):
        return "spectral"
    return None


def _read(path: Path, preload, workspace, expected):
    with path.open("rb", buffering=0) as stream:
        header = stream.read(58)
        if len(header) < 58 or header[:6] not in (b"FCS3.0", b"FCS3.1", b"FCS2.0", b"FCS3.2"):
            raise AnalysisError("需要 FCS 2.0、3.0、3.1 或 3.2 单数据集文件")
        if header[10:18].strip() and int(header[10:18]) < 58:
            raise AnalysisError("TEXT 起始位置无效")
        before = os.fstat(stream.fileno())
        review = None
        if header[:6] in (b"FCS2.0", b"FCS3.2"):
            from .fcs_compat import parse
            f = parse(stream, header, before.st_size)
            review = f.review
        else:
            f = _flow(stream, True)
            if f.text["mode"].upper() != "L" or f.data_type.upper() not in ("F", "D", "I"):
                raise AnalysisError("仅支持列表模式的 F、D、I 数据")
        if f.channel_count < 1 or f.event_count < 0:
            raise AnalysisError("数据区大小与 $TOT 或 $PAR 不符")
        channels = _channels(f)
        time_value = f.text.get("timestep", "").strip()
        step = float(time_value) if time_value else None
        if step is not None and (not np.isfinite(step) or step <= 0):
            raise AnalysisError("$TIMESTEP 必须为正数")
        digest = sha256()
        snapshot = (_WorkspaceColumns(workspace, path, before, expected)
                    if workspace is not None and (expected or ram() <= 8 << 30 or isinstance(preload, PanelPreload)) else None)
        raw, acquired = event_matrices(stream, f, channels, step, digest, preload, snapshot)
        after = path.stat()
        if _identity(before) != _identity(after):
            raise AnalysisError("导入期间原始 FCS 已改变，请重新导入")
        fingerprint = expected if snapshot and snapshot.hit else digest.hexdigest()
        if snapshot and snapshot.path is not None:
            snapshot.publish(raw._source, fingerprint)
        if snapshot and snapshot.reader is not None:
            acquired.snapshot = snapshot.reader
    spill = {k: f.text[k] for k in ("spillover", "spill") if k in f.text}
    return Sample(path.name, fingerprint, f.version, channels, step, spill, raw, acquired,
                  review or _processing_hint(path.name, f.text, channels))


def read_sample(path, *, preload=(), workspace=None, expected=None):
    """Validate the full file or reuse its verified snapshot within the same workspace."""
    path = Path(path)
    try:
        return _read(path, preload, workspace, expected)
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
            # 3.2 features can share an analyte or a multi-word field label.
            # Still require unique PnN and an exact marker/unit match per PnN.
            if key and key in markers and len(samples) > 1 and s.version != "3.2":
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

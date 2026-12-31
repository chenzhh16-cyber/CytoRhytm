"""Per-worker caches. No analysis ever uses a quantized event value."""
from collections import OrderedDict, namedtuple
from collections.abc import Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
from functools import lru_cache
import os
import sys
from threading import Lock
from time import monotonic, sleep

import numpy as np

if sys.platform == "darwin":
    import fcntl


@contextmanager
def rendering(workspace):
    """Advertise an active frame to the batch reader without waiting for it."""
    fd = None
    if workspace is not None and sys.platform == "darwin":
        try:
            # A private directory shared by both workers. Closing the handle
            # (including process termination) also clears the advisory lock.
            fd = os.open(workspace, os.O_RDONLY | os.O_DIRECTORY)
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError:
            pass
    try:
        yield
    finally:
        if fd is not None:
            os.close(fd)


def yield_to_render(workspace, size):
    """Bound the delay per read so continuous navigation cannot starve a report."""
    if workspace is None or sys.platform != "darwin":
        return
    deadline = monotonic() + min(.35, size / (128 << 20))
    try:
        fd = os.open(workspace, os.O_RDONLY | os.O_DIRECTORY)
        try:
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return  # Release immediately, before touching any data.
                except BlockingIOError:
                    remaining = deadline - monotonic()
                    if remaining <= 0:
                        return
                    sleep(min(.01, remaining))
        finally:
            os.close(fd)
    except OSError:
        pass  # Optional scheduling hint, never required for correctness.


def config_key(value):
    """Immutable snapshot. Accept Swift's 1.0 → 1 round trip but never True → 1."""
    if isinstance(value, dict):
        return frozenset((k, config_key(v)) for k, v in value.items())
    if isinstance(value, list):
        return tuple(map(config_key, value))
    if isinstance(value, bool):
        return (bool, value)
    return value


@lru_cache(maxsize=1)
def ram():
    try:
        size = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")
        if size > 0:
            return size
    except (OSError, ValueError, AttributeError):
        pass
    return 4 << 30


Info = namedtuple("Info", "hits misses maxsize currsize")


@lru_cache(maxsize=1)
def column_workers():
    """Size independent channel transforms for performance cores on Apple silicon."""
    if sys.platform == "darwin":
        import ctypes as ct
        try:
            query = ct.CDLL(None).sysctlbyname
            query.argtypes = [ct.c_char_p, ct.c_void_p, ct.POINTER(ct.c_size_t), ct.c_void_p, ct.c_size_t]
            count = ct.c_int()
            length = ct.c_size_t(ct.sizeof(count))
            if (query(b"hw.perflevel0.physicalcpu", ct.byref(count), ct.byref(length), None, 0) == 0
                    and length.value == ct.sizeof(count) and count.value > 0):
                return min(8, max(6, count.value))
        except (AttributeError, OSError):
            pass
    return 6


def worker_budget(rows, limit=6, *, transforms=False):
    """Bound simultaneous tube/column scratch space even on very large inputs."""
    # Logicle is compute bound. Median partitions and gate scans compete
    # for memory bandwidth, so keep their existing six-worker ceiling.
    ceiling = column_workers() if transforms else 6
    return max(1, min(limit, ceiling, os.cpu_count() or 4, ram() // max(1, rows * 1024)))


class ColumnCache:
    """Byte-bounded LRU. Reserve at most a quarter for recently used active axes."""
    def __init__(self, lookup, budget=None):
        self.lookup = lookup
        self.budget = budget if budget is not None else min(2 << 30, ram() // 16)
        self.active = 0
        self.entries = OrderedDict()
        self.size = self.hits = self.misses = 0
        self.lock = Lock()

    def cache_info(self):
        with self.lock:
            return Info(self.hits, self.misses, self.budget, self.size)

    def resize(self, budget):
        with self.lock:
            self.budget = budget
            self._trim()

    def trim_inactive(self):
        """Release cold transforms without permanently lowering the LRU budget."""
        with self.lock:
            for key in list(self.entries):
                if key[0] != self.active:
                    self.size -= self.entries.pop(key)[1]
            while self.size > self.budget // 4:
                self.size -= self.entries.popitem(last=False)[1][1]

    def _trim(self):
        if self.size <= self.budget and len(self.entries) <= 4096:
            return
        protected = sum(v[1] for k,v in self.entries.items() if k[0] == self.active)
        for k in list(self.entries):
            if self.size <= self.budget and len(self.entries) <= 4096:
                break
            if k[0] == self.active:
                if protected <= self.budget // 4 and len(self.entries) <= 4096:
                    continue
                protected -= self.entries[k][1]
            self.size -= self.entries.pop(k)[1]

    def subset(self, index, name, scale, rows):
        """Use an existing full column without forcing a full transform on a miss."""
        key = index, name, scale
        with self.lock:
            if key not in self.entries:
                return None
            self.hits += 1
            self.entries.move_to_end(key)
            col, valid = self.entries[key][0]
        return col[rows], None if valid is None else valid[rows]

    def __call__(self, index, name, scale):
        key = index, name, scale
        with self.lock:
            if key in self.entries:
                self.hits += 1
                self.entries.move_to_end(key)
                return self.entries[key][0]
            self.misses += 1
        result = self.lookup(*key)
        # Linear views share an eager sample. A lazily decoded linear column
        # owns its storage and can outlive the decoder's smaller cache.
        size = 256 + sum(a.nbytes for a in result if a is not None
                         and (scale != "linear" or a.flags.owndata))
        if size > self.budget:
            return result
        with self.lock:
            if key in self.entries:
                return self.entries[key][0]
            self.entries[key] = (result, size)
            self.size += size
            self._trim()
        return result


@dataclass(frozen=True, eq=False)
class Population:
    bits: np.ndarray
    count: int
    token: object = field(default_factory=object)


class Masks(Mapping):
    """Immutable population records shared across adjacent revisions of a tube.

    Unpack only the requested column, in original row order. Statistics keys
    carry tiny identity tokens, never references to evicted event arrays.
    """
    def __init__(self, n):
        self.n = n
        self.records = {}
        self.by_rule = {}
        self.full_rules = None

    def __len__(self):
        return len(self.records)

    def __iter__(self):
        return iter(self.records)

    def __contains__(self, name):
        return name in self.records

    def __getitem__(self, name):
        return np.unpackbits(self.records[name].bits, count=self.n, bitorder="little").view(bool)

    def add(self, name, values, parent=None, key=None):
        bits = np.packbits(values, bitorder="little")
        if parent is not None:
            bits &= self.records[parent].bits
        count = int(np.bitwise_count(bits).sum())
        bits.setflags(write=False)
        record = Population(bits, count)
        self.records[name] = record
        if key is not None:
            self.by_rule[key] = record

    def reuse(self, name, parent, rule, previous):
        key = (self.records[parent].token,
               config_key({k:v for k,v in rule.items() if k not in ("id","parent")}))
        if previous is not None:
            record = previous.by_rule.get(key)
            if record is None and previous.full_rules is not None:
                record = previous.full_rules.get(key)
            if record is not None:
                self.records[name] = self.by_rule[key] = record
        return key

    def overlap(self, a, b):
        return int(np.bitwise_count(self.records[a].bits & self.records[b].bits).sum())


class GateSnapshot:
    """Atomic packed masks and counts shared by workers and saved projects.

    Parent digests cover the whole chain, including the actual per-tube matrix,
    time axis and cleaning. No dependency on sample position or display state.
    """
    limit = 128 << 20
    # Bump when gating, preparation or the record format changes.
    version = b"CytoRhytm/masks/2"

    def __init__(self, directory, prepared, exclusion, gates):
        from hashlib import sha256
        import json

        def digest(parent, value):
            return sha256(parent + json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).digest()

        sample = prepared.sample
        self.path = directory / (sample.fingerprint + ".masks")
        self.width = (len(sample.raw) + 7) // 8
        self.keys = {"All": digest(self.version, [sample.fingerprint, len(sample.raw), prepared.compensation,
                                         prepared.time_axis, exclusion])}
        for rule in gates:
            parent = self.keys.get(rule.get("parent", "All"))
            if parent is not None:
                # Naming a newly drawn gate can happen entirely in the UI.
                # The parent digest already identifies the parent population.
                self.keys[rule["id"]] = digest(parent, {k: v for k, v in rule.items()
                                                       if k not in ("id", "parent")})
        self.records = {}
        try:
            with self.path.open("rb") as stream:
                size = os.fstat(stream.fileno()).st_size
                if size > self.limit:
                    return
                data = stream.read(size + 1)
        except OSError:
            return
        stride = 40 + self.width
        if (len(data) > self.limit or len(data) < 32 or (len(data)-32) % stride or
                sha256(memoryview(data)[32:]).digest() != data[:32]):
            return
        for offset in range(32, len(data), stride):
            count = int.from_bytes(data[offset+32:offset+40], "little")
            if count <= len(sample.raw):
                bits = np.frombuffer(data, np.uint8, self.width, offset+40)
                self.records[data[offset:offset+32]] = Population(bits, count)

    def get(self, name):
        record = self.records.get(self.keys.get(name))
        if record is not None:
            # Don't pin the rest of the file for the lifetime of one gate.
            bits = record.bits.copy()
            bits.setflags(write=False)
            return Population(bits, record.count)

    def publish(self, masks):
        from hashlib import sha256
        from uuid import uuid4
        if (self.width + 40) * len(masks) + 32 > self.limit:
            return
        if all(self.keys[name] in self.records for name in masks):
            return
        temp = self.path.with_suffix("." + uuid4().hex)
        try:
            with temp.open("xb") as stream:
                checksum = sha256()
                stream.write(bytes(32))
                for name, record in masks.records.items():
                    for part in (self.keys[name], record.count.to_bytes(8, "little"), record.bits):
                        checksum.update(part)
                        stream.write(part)
                stream.seek(0)
                stream.write(checksum.digest())
            temp.replace(self.path)
        except OSError:
            # Disk pressure must never prevent gating or change counts.
            try:
                temp.unlink()
            except OSError:
                pass

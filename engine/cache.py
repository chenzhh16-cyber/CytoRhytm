"""Per-worker caches. No analysis ever uses a quantized event value."""
from collections import OrderedDict, namedtuple
from collections.abc import Mapping
from dataclasses import dataclass, field
from functools import lru_cache
import os
from threading import Lock

import numpy as np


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
        # A linear column is a view into the already accounted sample.
        size = 256 + sum(a.nbytes for a in result if a is not None and scale != "linear")
        if size > self.budget:
            return result
        with self.lock:
            if key in self.entries:
                return self.entries[key][0]
            self.entries[key] = (result, size)
            self.size += size
            if self.size > self.budget or len(self.entries) > 4096:
                protected = sum(v[1] for k,v in self.entries.items() if k[0] == self.active)
                for k in list(self.entries):
                    if self.size <= self.budget and len(self.entries) <= 4096:
                        break
                    if k[0] == self.active:
                        if protected <= self.budget // 4 and len(self.entries) <= 4096:
                            continue
                        protected -= self.entries[k][1]
                    self.size -= self.entries.pop(k)[1]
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
        if previous is not None and key in previous.by_rule:
            self.records[name] = self.by_rule[key] = previous.by_rule[key]
        return key

    def overlap(self, a, b):
        return int(np.bitwise_count(self.records[a].bits & self.records[b].bits).sum())

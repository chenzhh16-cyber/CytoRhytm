"""Optional lossless display columns, private to one foreground worker."""
from collections import OrderedDict
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import tempfile
from threading import Lock
import weakref

import numpy as np

from .fcs import ColumnMatrix, mapped_array, _hash_bytes, _identity


class _Mapping:
    def __init__(self, path, key, count):
        self.path = path
        with path.open("rb") as stream:
            st = os.fstat(stream.fileno())
            if st.st_size != 32 + count * 4:
                raise ValueError("invalid column length")
            self.identity = _identity(st)
            self.values = mapped_array(stream, (count,), dtype=np.float32, offset=32)
            digest = sha256(key)
            digest.update(memoryview(self.values))
            if digest.digest() != stream.read(32):
                raise ValueError("invalid column digest")

    def current(self):
        try:
            if _identity(self.path.stat()) == self.identity:
                return self.values
        except OSError:
            pass
        return None


class DisplayColumns:
    """The matrix borrows mappings weakly. Eviction never closes a reader's array."""
    def __init__(self, directory, budget=2 << 30, max_maps=128):
        self.directory = directory
        self.storage = None
        self.budget = budget
        self.max_maps = max_maps
        self.files = OrderedDict()
        self.active = OrderedDict()
        self.size = 0
        self.lock = Lock()

    def trim(self):
        with self.lock:
            self.active.clear()

    def request(self, prepared, names, fingerprint):
        data = prepared.corrected
        sample = prepared.sample
        if (not isinstance(data, ColumnMatrix) or data is not sample.acquired
                or data.snapshot is None or data.snapshot.fingerprint != fingerprint
                or sample.fingerprint != fingerprint or prepared.compensation.get("applied")
                or prepared.time_axis or not len(data) or not hasattr(os, "pread")):
            return
        source = data._source
        if (source.dtype != np.float32 or source.flags.writeable or not source.flags.c_contiguous
                or data._marker_source is not source):
            return
        detectors = sample.detectors
        with self.lock:
            todo = {}
            for name in dict.fromkeys(names):
                if name not in detectors:
                    continue
                index = detectors.index(name)
                if sample.channels[index].role != "signal" or data.unscaled_column(index) is None:
                    continue
                with data._lock:
                    if index in data._columns:
                        continue
                key = sha256(json.dumps(["display-v1", fingerprint, detectors, data.shape,
                                         index, source.dtype.str, prepared.compensation,
                                         prepared.time_axis], sort_keys=True).encode()).digest()
                if not self._attach(data, index, key):
                    todo[index] = key
            if todo:
                try:
                    self._build(data, todo)
                except (OSError, EOFError, ValueError, MemoryError, OverflowError):
                    # An optional cache failure must leave the validated matrix usable.
                    return

    def _drop(self, key):
        path, size = self.files[key]
        self.active.pop(key, None)
        path.unlink(missing_ok=True)
        del self.files[key]
        self.size -= size

    def _attach(self, data, index, key):
        if key not in self.files:
            return False
        try:
            entry = self.active.get(key)
            if entry is None or entry.current() is None:
                entry = _Mapping(self.files[key][0], key, len(data))
            self.files.move_to_end(key)
            self.active[key] = entry
            self.active.move_to_end(key)
            while len(self.active) > self.max_maps:
                self.active.popitem(last=False)
            with data._lock:
                data.display_columns[index] = entry
            return True
        except (OSError, ValueError, MemoryError, OverflowError):
            try:
                self._drop(key)
            except OSError:
                # Do not overwrite or stop accounting for an undeletable file.
                return True
            return False

    def _build(self, data, todo):
        size = len(data) * 4 + 32
        required = size * len(todo)
        if required > self.budget or shutil.disk_usage(self.directory).free < required + (2 << 30):
            return
        if self.storage is None:
            self.storage = tempfile.TemporaryDirectory(prefix="display-", dir=self.directory,
                                                       ignore_cleanup_errors=True)
            weakref.finalize(self, self.storage.cleanup)
        root = Path(self.storage.name)
        while self.size + required > self.budget:
            self._drop(next(iter(self.files)))

        snapshot = data.snapshot
        stride = 4 * data.shape[1]
        rows = max(1, (4 << 20) // stride)
        with ExitStack() as stack:
            src = stack.enter_context(snapshot.path.open("rb"))
            verify = snapshot.check(src)
            if verify:
                source_digest = sha256()
                _hash_bytes(src, source_digest, snapshot.offset)
            outputs = {}
            for index, key in todo.items():
                path = root / (key.hex() + ".tmp")
                stream = path.open("xb")
                stack.callback(path.unlink, missing_ok=True)
                stack.enter_context(stream)
                stream.seek(32)
                outputs[index] = stream, sha256(key), path
            for first in range(0, len(data), rows):
                length = min(rows, len(data) - first) * stride
                block = os.pread(src.fileno(), length, snapshot.offset + first * stride)
                if len(block) != length:
                    raise OSError("incomplete snapshot")
                if verify:
                    source_digest.update(block)
                events = np.frombuffer(block, np.float32).reshape(-1, data.shape[1])
                for index, (stream, digest, _) in outputs.items():
                    col = np.ascontiguousarray(events[:, index])
                    digest.update(memoryview(col))
                    stream.write(memoryview(col).cast("B"))
            if verify:
                src.seek(snapshot.offset + data._source.nbytes)
                _hash_bytes(src, source_digest, snapshot.identity[2] - src.tell())
                if source_digest.hexdigest() != snapshot.fingerprint:
                    raise OSError("invalid snapshot digest")
            if snapshot.check(src) != verify:
                raise OSError("snapshot changed during scan")
            for index, (stream, digest, tmp) in outputs.items():
                stream.seek(0)
                stream.write(digest.digest())
                stream.close()
                tmp.chmod(0o400)
                path = tmp.with_suffix(".dcol")
                tmp.replace(path)
                key = todo[index]
                self.files[key] = path, size
                self.size += size
                self._attach(data, index, key)

"""Private desktop links. The export paths never consume these display rows."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from hashlib import sha256
import os

import numpy as np

from . import reduction
from .cache import ram, worker_budget
from .fcs import AnalysisError, mapped_array


@dataclass
class Input:
    digest: str
    keys: np.ndarray
    tubes: tuple
    signature: tuple = ()
    blocks: tuple = ()
    points: np.ndarray | None = None
    ranges: tuple = ()


def _input(session, command, spec):
    width = 3 if command == "linkPopulation" else 2
    count, digest = spec["count"], spec["digest"]
    if type(count) is not int or count <= 0 or type(spec["upload"]) is not bool:
        raise AnalysisError("Invalid linked rows")
    if not spec["upload"]:
        cached = session.links.get(command)
        if cached and cached.digest == digest and len(cached.keys) == count:
            return cached
        return None
    # Swift writes atomically into this worker's private directory. Detach the
    # inode before retaining it, so no later upload can truncate a live mapping.
    path = session.directory / "link-input.u32"
    try:
        with path.open("rb") as stream:
            path.unlink()
            if os.fstat(stream.fileno()).st_size != count * width * 4:
                raise AnalysisError("Invalid linked rows")
            raw = mapped_array(stream, (count, width), dtype="<u4")
    except FileNotFoundError:
        return None
    if sha256(raw).hexdigest() != digest:
        raise AnalysisError("Invalid linked row digest")
    keys = raw[:, :2]  # Strided view of assignments, no packed-pair copy.
    tubes = keys[:, 0]
    if np.any(tubes[1:] < tubes[:-1]):
        raise AnalysisError("UMAP 样本索引无效")
    starts = np.r_[0, np.flatnonzero(tubes[1:] != tubes[:-1]) + 1]
    return Input(digest, keys, tuple(tubes[starts].tolist()))


def _view(session, project, tubes):
    # Revalidate source identities, preparation and deferred gates every time.
    # A digest proves row identity only, never sample or population validity.
    if session.training_scope is not None or (session.key is None and project["fingerprints"]):
        indices, parent, hashes = session.training_scope or ((), None, None)
        if (hashes != tuple(project["fingerprints"]) or project["focus"] not in ("All", parent)
                or not set(tubes).issubset(indices)):
            indices, parent = tubes, project["focus"]
        return session.analysis_view(project, indices, parent, linking=True)
    session.evaluate(project, deferred=set() if tubes == (project["selected"],) else None)
    return session


def _chunks(blocks, size):
    for block in blocks:
        for start in range(block.start, block.stop, size):
            stop = min(start + size, block.stop)
            offset = start - block.start
            rows = block.rows
            if isinstance(rows, slice):
                first = rows.start + offset
                rows = slice(first, first + stop - start)
            else:
                rows = rows[offset:offset + stop - start]
            yield block._replace(start=start, stop=stop, rows=rows)


def _columns(view, blocks, names, output, background):
    scales = {c.detector: "logicle" if c.role == "signal" else "linear"
              for c in view.panel.samples[0].channels}
    if not set(names) <= scales.keys():
        raise AnalysisError("UMAP 通道或门无效")
    destinations = {}
    for j, name in enumerate(names):
        destinations.setdefault(name, []).append(j)

    def fill(job):
        block, name = job
        col = reduction.read_column(view, block, name, scales[name])
        for j in destinations[name]:
            output[block.start:block.stop, j] = col

    # Split a single very large tube as well as distributing independent
    # tubes. Only bounded slices are decoded/transformed in each worker.
    small = ram() <= 8 << 30
    limit = (2 if small else 4) if background else (4 if small else 6)
    size = 65536 if small else 131072
    if len(destinations) == 1 and len(blocks) < limit:
        # A lone new marker can no longer parallelize across X/Y/color.
        size = min(size, max(16384, (len(output) + limit - 1) // limit))
    chunks = tuple(_chunks(blocks, size))
    jobs = [(block, name) for block in chunks for name in destinations]
    largest = max(b.stop - b.start for b in chunks)
    workers = worker_budget(largest, min(limit, len(jobs)), transforms=True)
    if workers > 1 and largest >= 4096:
        with ThreadPoolExecutor(workers, thread_name_prefix="link") as pool:
            for _ in pool.map(fill, jobs):
                pass
    else:
        for job in jobs:
            fill(job)


def _normalize(col):
    # Same float32 operations and global (not per-chunk) limits as reduction.link.
    low, high = float(col.min()), float(col.max())
    if not np.isfinite([low, high]).all():
        raise AnalysisError("UMAP 通道具有非有限数值")
    pad = (high-low)*.035 if high > low else 1.
    col -= low-pad
    col /= high-low+2*pad
    return low, high, pad


def link(session, project, message):
    command = message["command"]
    rows = _input(session, command, message["toolInput"])
    if rows is None:
        return dict(needRows=True)
    view = _view(session, project, rows.tubes)
    gate, x, y = project["focus"], project["x"], project["y"]
    if any(i >= len(view.masks) or view.masks[i] is None or gate not in view.masks[i] for i in rows.tubes):
        raise AnalysisError("UMAP 通道或门无效")
    # A mask token belongs to exactly one prepared sample + cleaning + gate
    # lineage. Include the current slot since a warm panel may have reordered.
    slots = getattr(view, "slots", {})
    signature = (x, y, gate, tuple((slots.get(i, i), view.masks[i].records[gate].token)
                                   for i in rows.tubes))
    reuse = rows.signature == signature and rows.points is not None
    blocks = rows.blocks if reuse else tuple(reduction.row_blocks(view, rows.keys))
    color = message.get("color")
    n = len(rows.keys)
    marker = color or x
    if reuse and marker in (x, y):
        # Returning to the uncolored view uses the already normalized X.
        axis = 0 if marker == x else 1
        data = rows.points[:, axis:axis+1]
        ranges = (*rows.ranges[:2], rows.ranges[axis])
    elif reuse:
        data = np.empty((n, 1), dtype="<f4")
        _columns(view, blocks, [marker], data, session.background)
        ranges = (*rows.ranges[:2], _normalize(data[:, 0]))
    else:
        data = np.empty((n, 4), dtype="<f4")
        _columns(view, blocks, [x, y, marker], data, session.background)
        ranges = tuple(_normalize(data[:, j]) for j in range(3))
        for block in blocks:
            mask = view.masks[rows.keys[block.start, 0]]
            data[block.start:block.stop, 3] = mask[gate][block.rows]
    legend = reduction.color_scale(view, color, *ranges[-1]) if color else None
    limits = [[lo-pad, hi+pad] for lo, hi, pad in ranges[:2]]

    path = session.directory / "linked.f32"
    path.unlink(missing_ok=True)
    with path.open("xb") as stream:
        if reuse:
            # Both clients retain the old immutable result. Copy only one
            # output tile at a time, replacing its freshly normalized marker.
            tile = np.empty((min(n, 65536), 4), dtype="<f4")
            for start in range(0, n, len(tile)):
                stop = min(start + len(tile), n)
                part = tile[:stop-start]
                part[:] = rows.points[start:stop]
                part[:, 2] = data[start:stop, 0]
                part.tofile(stream)
        else:
            data.tofile(stream)

    # Keep at most one mapping per format. Both input and output are
    # file-backed, read-only and reclaimable under memory pressure.
    budget = min(512 << 20, ram() // 32)
    if not reuse:
        # Only X, Y and the gate are reused. Keep the first immutable map:
        # remapping each freshly written file can force a disk sync on macOS.
        session.links.pop(command, None)
        input_bytes = rows.keys.strides[0] * n
        if input_bytes <= budget:
            rows.points = None
            if input_bytes + 16*n <= budget:
                try:
                    with path.open("rb") as stream:
                        rows.points = mapped_array(stream, (n, 4), dtype="<f4")
                except (MemoryError, OSError):
                    # Swift can still consume the completed file.
                    pass
            rows.signature, rows.blocks, rows.ranges = signature, blocks, ranges
            session.links[command] = rows
    return dict(limits=limits, colorScale=legend)

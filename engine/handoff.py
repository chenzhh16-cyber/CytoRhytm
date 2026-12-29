"""Join selected analysis snapshots to the complete, original FCS row space."""
import csv
import gzip
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np

from . import handoff_readers
from .fcs import AnalysisError
from .run import _channels, _describe, _event_blocks, read_plan


def _require(condition):
    if not condition:
        raise AnalysisError("Invalid or stale export data / 导出数据与当前样本或父门不匹配")


def _matrix(path, count, width, dtype):
    _require(path.is_file() and path.stat().st_size == count * width * 4)
    if not count:
        return np.empty((0, width), dtype=dtype)
    return np.memmap(path, mode="r", dtype=dtype, shape=(count, width))


def _join(session, run, *, embedding):
    """Return sorted original row indices and values for each participating tube."""
    if run is None:
        return {}
    opts = run["options"]
    indices, parent = opts["indices"], opts["parent"]
    samples = session.panel.samples
    _require(indices and all(type(i) is int and 0 <= i < len(samples) for i in indices)
             and indices == sorted(set(indices))
             and run["fingerprints"] == [samples[i].fingerprint for i in indices]
             and all(parent in session.masks[i] for i in indices))
    available = sum(session.masks[i].records[parent].count for i in indices)
    root = session.directory
    if embedding:
        details = run["details"]
        n = details["count"]
        _require(type(n) is int and 0 < n <= available and details["available"] == available)
        keys = _matrix(root / "handoff-keys.u32", n, 2, "<u4")
        values = _matrix(root / "handoff-xy.f32", n, 2, "<f4")
    else:
        k = opts["k"]
        _require(type(k) is int and 1 <= k <= 64 and opts["kind"] == "clusters")
        data = _matrix(root / "handoff-labels.u32", available, 3, "<u4")
        keys, values = data[:, :2], data[:, 2]

    # Saved Mac runs are already ordered. Only copy a run for an unordered input.
    tubes = keys[:, 0]
    if np.any(tubes[1:] < tubes[:-1]):
        order = np.argsort(tubes, kind="stable")
        keys, values = keys[order], values[order]
        tubes = keys[:, 0]
    output = {}
    cursor = 0
    for i in indices:
        end = int(np.searchsorted(tubes, i, side="right"))
        rows, part = keys[cursor:end, 1], values[cursor:end]
        if len(rows):
            _require(tubes[cursor] == i)
            if np.any(rows[1:] < rows[:-1]):
                order = np.argsort(rows)
                rows, part = rows[order], part[order]
            _require(rows[-1] < session.masks[i].n and np.all(rows[1:] != rows[:-1]))
            _require(session.masks[i][parent][rows].all())
        if embedding:
            _require(np.isfinite(part).all())
        else:
            # Sampling can limit training, never assignment or its denominator.
            _require(len(rows) == session.masks[i].records[parent].count and np.all(part < k))
        output[i] = rows, part
        cursor = end
    _require(cursor == len(keys))
    return output


def _block(run, start, stop):
    if run is None:
        return ()
    rows, values = run
    lo, hi = rows.searchsorted(np.array([start, stop], dtype=rows.dtype))
    return zip((rows[lo:hi] - start).tolist(), values[lo:hi].tolist())


def _events(stream, sample_id, masks, gates, embedding, clusters, names):
    # Gate rows are bounded by _event_blocks. Only materialize optional fields
    # for this block, including when an embedding covers millions of events.
    for start, stop, body in _event_blocks(sample_id, masks, gates):
        if embedding is None and clusters is None:
            stream.write(body.replace(b"\r\n", b",,,\r\n"))
            continue
        coords = [b","] * (stop - start)
        labels = [b""] * (stop - start)
        for row, (x, y) in _block(embedding, start, stop):
            coords[row] = f"{x:.9g},{y:.9g}".encode("ascii")
        for row, label in _block(clusters, start, stop):
            labels[row] = names[label].encode("ascii")
        stream.write(b"".join(line + b"," + xy + b"," + label + b"\r\n"
                              for line, xy, label in zip(body.splitlines(), coords, labels, strict=True)))


def _table(folder, filename, header, rows):
    with (folder / filename).open("w", encoding="utf-8", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(header)
        writer.writerows(rows)


def _write(folder, session, plan, info):
    samples = session.panel.samples
    groups = info["groups"]
    subjects = info.get("biologicalIDs", [""] * len(samples))
    _require(isinstance(groups, list) and isinstance(subjects, list)
             and len(groups) == len(subjects) == len(samples)
             and all(isinstance(v, str) for v in [*groups, *subjects]))
    has_subjects = any(subjects)
    maps = _join(session, info.get("umap"), embedding=True)
    clusters = _join(session, info.get("cluster"), embedding=False)
    names = []
    if clusters:
        opts = info["cluster"]["options"]
        prefix = "M" if opts.get("algorithm") == "flowsom" else "C"
        names = [prefix + str(i+1) for i in range(opts["k"])]

    gates = list(dict.fromkeys(rule["id"] for rules in session.rules for rule in rules))
    manifest = _describe(session.panel)
    manifest["handoff"] = dict(schema=1, row_index_base=0, gate_prefix="gate:", **info)
    rows, counts = [], []
    with (folder / "events.csv.gz").open("xb") as raw, gzip.GzipFile(
            fileobj=raw, mode="wb", compresslevel=1, mtime=0) as events:
        header = StringIO()
        csv.writer(header).writerow(["sample_id", "row_index", "All", *("gate:" + g for g in gates),
                                     "umap_1", "umap_2", "cluster"])
        events.write(header.getvalue().encode("utf-8"))
        for i, sample in enumerate(samples):
            masks = session.masks[i]
            record = manifest["samples"][i]
            record.update(compensation=session.prepared[i].compensation, statistics=session.summaries[i])
            row = [sample.id, sample.name, groups[i], masks.n, masks.records["All"].count]
            if has_subjects:
                row.append(subjects[i])
            rows.append(row)
            if i in clusters:
                labels = clusters[i][1]
                sizes = np.bincount(labels, minlength=len(names))
                counts.extend((sample.id, name, size, len(labels)) for name, size in zip(names, sizes))
            _events(events, sample.id, masks, gates, maps.get(i), clusters.get(i), names)

    _table(folder, "samples.csv", ["sample_id", "sample", "group", "acquired", "retained"]
           + (["biological_id"] if has_subjects else []), rows)
    _table(folder, "cluster_counts.csv", ["sample_id", "cluster", "count", "parent_count"], counts)
    fields = ["gate_id", "parent_id", "count", "parent_count", "pct_parent", "pct_all"]
    _table(folder, "statistics.csv", ["sample_id", *fields],
           ([s.id, *(stat[key] for key in fields)] for s, stats in zip(samples, session.summaries) for stat in stats))
    with (folder / "channels.csv").open("w", encoding="utf-8", newline="") as stream:
        _channels(session.panel, stream)
    for name, value in (("manifest.json", manifest), ("plan.json", plan)):
        (folder / name).write_text(json.dumps(value, ensure_ascii=False, allow_nan=False, indent=2),
                                  encoding="utf-8")
    for name, text in (("import.py", handoff_readers.PYTHON), ("import.R", handoff_readers.R),
                       ("README.md", handoff_readers.README)):
        (folder / name).write_text(text, encoding="utf-8")


def export(session, plan):
    from .desktop import source_key

    root = session.directory
    target = root / "handoff"
    if target.exists() or target.is_symlink():
        raise AnalysisError("Export folder already exists / 导出文件夹已存在")
    info = read_plan(root / "handoff.json")
    with TemporaryDirectory(dir=root) as tmp:
        folder = Path(tmp) / "bundle"
        folder.mkdir(mode=0o700)
        _write(folder, session, plan, info)
        if any(source_key(key[0]) != key for key in session.key):
            raise AnalysisError("Source FCS changed during export / 导出期间原始 FCS 已改变")
        folder.rename(target)

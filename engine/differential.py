"""Exploratory contrasts on independent tubes from one saved clustering."""
from hashlib import sha256
import warnings

import numpy as np
from scipy.stats import false_discovery_control, ttest_ind

from . import marker_ranks
from .fcs import AnalysisError, ColumnMatrix
from .reduction import row_blocks


_MEDIANS = object()
_BLOCK = 100_000


def _validate(session, project, options):
    k, minimum = options["k"], options["minimum"]
    markers, tubes = options["markers"], options["tubes"]
    if (type(k) is not int or not 1 <= k <= 64 or type(minimum) is not int or minimum < 1
            or not markers or len(set(markers)) != len(markers)
            or not set(markers) <= set(session.panel.detectors)
            or options.get("confirmed") is not True or type(options.get("adjusted")) is not bool
            or options["adjusted"] != ("residual" in options)):
        raise AnalysisError("Check clustering and replicate settings / 请核对分群与独立重复设置")
    last = -1
    ids, groups, hashes = set(), set(), set()
    for tube in tubes:
        i, sizes, arm = tube["index"], tube["sizes"], tube["arm"]
        if (type(i) is not int or not last < i < len(project["fingerprints"])
                or project["fingerprints"][i] != tube["sha"] or tube["sha"] in hashes
                or len(sizes) != k or any(type(n) is not int or n < 0 for n in sizes)
                or type(arm) is not int or arm not in (0, 1, 2)):
            raise AnalysisError("Stale clustering or invalid tube / 分群已失效或样本无效")
        hashes.add(tube["sha"])
        last = i
        if arm:
            key = tube["replicate"].strip().casefold()
            if not key or key in ids:
                raise AnalysisError("Use one tube per biological sample / 每个生物学样本仅可纳入一管")
            ids.add(key)
            groups.add(arm)
    if groups != {1, 2}:
        raise AnalysisError("Select both groups / 请为两组选择样本")


def _medians(prepared, rows, labels, sizes, markers):
    # Reuse a single permutation per tube. Never modify the source column.
    order = np.argsort(labels, kind="stable")
    indices = rows[order]
    boundaries = np.cumsum([0] + sizes)
    slices = [slice(a, b) for a, b in zip(boundaries, boundaries[1:])]
    data = prepared.corrected
    for marker in markers:
        col = prepared.sample.detectors.index(marker)
        compact = data.unscaled_column(col) if isinstance(data, ColumnMatrix) else None
        # Advanced indexing owns this buffer. Only validated unscaled columns
        # can stay in float32 through partition, never through averaging.
        values = compact[indices] if compact is not None else np.asarray(data[indices, col], dtype=np.float64)
        medians = []
        for n, sl in zip(sizes, slices):
            group = values[sl]
            if not n or (compact is None and not np.isfinite(group).all()):
                medians.append(None)
                continue
            left, right = (n-1)//2, n//2
            group.partition([left, right])
            median = float(group[left])
            if left != right:
                median = (median + float(group[right])) / 2
            medians.append(median)
        yield medians


def _parent_matches(masks, parent, rows):
    """Compare every original row, including excluded tubes, with bounded scratch."""
    if parent not in masks or len(rows) != masks.records[parent].count:
        return False
    bits = masks.records[parent].bits
    offset = 0
    width = max(1, _BLOCK // 8)
    for start in range(0, len(bits), width):
        n = min(width * 8, masks.n - start * 8)
        mask = np.unpackbits(bits[start:start+width], count=n, bitorder="little")
        expected = np.flatnonzero(mask)
        expected += start * 8
        if not np.array_equal(rows[offset:offset+len(expected)], expected):
            return False
        offset += len(expected)
    return offset == len(rows)


def _tube_medians(session, i, parent, block, sizes, markers):
    # Only after the complete row and size checks is one byte per label
    # lossless. A relabeling with unchanged cluster sizes must miss the cache.
    labels = np.asarray(block[:, 2], dtype=np.uint8)
    key = session.masks[i].records[parent].token, tuple(sizes), sha256(labels).digest()
    cache = session.stat_cache[i]
    last, saved = cache.get(_MEDIANS, (None, {}))
    values = saved.copy() if key == last else {}
    missing = [name for name in markers if name not in values]
    if marker_ranks.eligible(session, len(block), missing):
        blocks = [(part, start + part.start) for start in range(0, len(block), _BLOCK)
                  for part in row_blocks(session, block[start:start+_BLOCK, :2])]
        try:
            pairs = marker_ranks.select(session, blocks, labels, missing, np.asarray(sizes), None)
        except MemoryError:
            pairs = {}
        for name, pair in pairs.items():
            medians = pair.astype(np.float64).mean(axis=1)
            values[name] = [float(v) if n else None for v, n in zip(medians, sizes)]
        missing = [name for name in missing if name not in values]
    if missing:
        fallback = _medians(session.prepared[i], block[:, 1], labels, sizes, missing)
        values.update(zip(missing, fallback, strict=True))
    # One label set per tube. Keep no views into the label file or event data.
    recent = dict.fromkeys([*markers, *values])
    cache[_MEDIANS] = key, {name: values[name] for name in list(recent)[:128]}
    cache.move_to_end(_MEDIANS)
    if len(cache) > 512:
        cache.popitem(last=False)
    return [values[name] for name in markers]


def _contrast(cluster, marker, arms, values, states):
    # Small clusters still contribute their actual frequency, including zero.
    # Exclude noisy medians and small parent denominators from inference.
    valid = [state in ("ok", "rare") for state in states]
    a, b = ([v for arm, v, use in zip(arms, values, valid) if arm == group and use]
            for group in (1, 2))
    row = dict(cluster=cluster, marker=marker, values=values, states=states,
               nA=len(a), nB=len(b), low=sum(s in ("rare", "low", "smallParent") for s in states),
               missing=sum(v is None for v in values))
    if a:
        row["meanA"] = float(np.mean(a))
    if b:
        row["meanB"] = float(np.mean(b))
    if not a or not b:
        return dict(row, issue="missing")
    row["effect"] = row["meanB"] - row["meanA"]
    if min(len(a), len(b)) < 2:
        return dict(row, issue="small")
    if min(a) == max(a) and min(b) == max(b):
        return dict(row, issue="constant")
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)
        p = ttest_ind(b, a, equal_var=False, alternative="two-sided").pvalue
    if not np.isfinite(p):
        return dict(row, issue="undefined")
    return dict(row, p=float(p))


def run(session, project, options):
    """Read the complete (tube, original row, cluster) triples, including skipped tubes."""
    _validate(session, project, options)
    tubes, markers, minimum = options["tubes"], options["markers"], options["minimum"]
    parent, k = options["parent"], options["k"]
    path = session.directory / "tool-labels.bin"
    total = sum(sum(t["sizes"]) for t in tubes)
    if not total or not path.is_file() or path.stat().st_size != total * 12:
        raise AnalysisError("Missing or incomplete labels / 分群标签缺失或不完整")
    labels = np.memmap(path, dtype="<u4", mode="r", shape=(total, 3))
    # The shared worker initially evaluates the current project. When the user's
    # adjustment changed, re-prepare from source with the run's saved adjustment.
    if project.get("residual") != options.get("residual"):
        source = project.copy()
        source.pop("residual", None)
        if options["adjusted"]:
            source["residual"] = options["residual"]
        session.evaluate(source, publish=False)

    offset = 0
    included, expression = [], []
    for tube in tubes:
        i, sizes = tube["index"], tube["sizes"]
        count = sum(sizes)
        block = labels[offset:offset + count]
        offset += count
        counts = np.zeros(k, dtype=np.int64)
        for start in range(0, count, _BLOCK):
            part = block[start:start+_BLOCK]
            if not np.all(part[:, 0] == i) or np.any(part[:, 2] >= k):
                break
            counts += np.bincount(part[:, 2], minlength=k)
        if (not np.array_equal(counts, sizes)
                or not _parent_matches(session.masks[i], parent, block[:, 1])):
            raise AnalysisError("Clustering no longer matches parent / 原始事件、父门或群计数与分群不一致")
        if tube["arm"]:
            included.append(tube)
            expression.append(_tube_medians(session, i, parent, block, sizes, markers))

    arms = [t["arm"] for t in included]
    totals = [sum(t["sizes"]) for t in included]
    rows = []
    for j in range(k):
        counts = [t["sizes"][j] for t in included]
        values = [100. * n / d if d else None for n, d in zip(counts, totals)]
        states = ["emptyParent" if not d else "smallParent" if d < minimum else
                  "rare" if n < minimum else "ok" for n, d in zip(counts, totals)]
        rows.append(_contrast(j, None, arms, values, states))
        for h, marker in enumerate(markers):
            values = [tube[h][j] for tube in expression]
            states = ["emptyParent" if not d else "absent" if not n else "invalid" if v is None
                      else "low" if n < minimum else "ok" for n, d, v in zip(counts, totals, values)]
            rows.append(_contrast(j, marker, arms, values, states))

    # One family for the entire run, independent of the current UI filter.
    tested = [r for r in rows if "p" in r]
    if tested:
        for row, q in zip(tested, false_discovery_control([r["p"] for r in tested], method="bh")):
            row["q"] = float(q)
    return dict(rows=rows, tested=len(tested), indices=[t["index"] for t in included])

"""Versioned run records and local, all-or-nothing exports."""
from dataclasses import asdict
from importlib.metadata import version
import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np

from . import __version__
from .analysis import fields, prepare
from .fcs import AnalysisError, align, read_sample
from .gates import populations, statistics


def _unique_keys(items):
    obj = {}
    for key, value in items:
        if key in obj:
            raise AnalysisError(f"JSON 键重复 {key}")
        obj[key] = value
    return obj


def read_plan(path):
    obj = json.loads(Path(path).read_text(encoding="utf-8-sig"), object_pairs_hook=_unique_keys)
    if not isinstance(obj, dict):
        raise AnalysisError("分析方案必须是 JSON 对象")
    return obj


def _describe(panel):
    samples = []
    for sample, order in zip(panel.samples, panel.columns):
        samples.append({
            "sample_id": sample.id, "file": sample.name, "sha256": sample.fingerprint,
            "dataset_index": 0, "fcs_version": sample.version, "event_count": len(sample.raw),
            "timestep": sample.timestep, "spill_keywords": sorted(sample.spill),
            "compensation": {"state": "unknown"},
            "channels": [asdict(c) for c in sample.channels],
            "panel_to_source": [i + 1 for i in order],
        })
    return {
        "schema": 1, "engine": __version__,
        "dependencies": {k: version(k) for k in ("flowio", "flowutils", "numpy")},
        "panel": list(panel.detectors), "samples": samples,
    }


def _safe_text(value):
    if value.lstrip().startswith(("=", "+", "-", "@")):
        return "'" + value
    return value


def _channels(panel, stream):
    writer = csv.writer(stream)
    writer.writerow(["sample_id", "panel_column", "source_column", "detector", "marker", "role", "unit"])
    for sample, order in zip(panel.samples, panel.columns):
        for position, j in enumerate(order, 1):
            c = sample.channels[j]
            writer.writerow([sample.id, position, c.number, _safe_text(c.detector),
                             _safe_text(c.marker), c.role, _safe_text(c.unit)])


def _analyze(panel, manifest, plan, folder):
    fields(plan, {"compensation", "per_sample", "transforms", "gates", "sample_gates", "time_axes", "exclusions"}, "方案",
           ["compensation", "gates"])
    overrides = plan.get("per_sample", {})
    exclusions = plan.get("exclusions", {})
    fields(exclusions,[s.id for s in panel.samples],"清洗规则")
    clocks = plan.get("time_axes", {})
    fields(clocks, [s.id for s in panel.samples], "WSP Time")
    fields(overrides, [s.id for s in panel.samples], "样本补偿设置")
    strategies = plan.get("sample_gates", {})
    fields(strategies, [s.id for s in panel.samples], "独立门")
    rules = [strategies.get(s.id, plan["gates"]) for s in panel.samples]
    if any(not isinstance(gs, list) or any(not isinstance(g, dict) or not isinstance(g.get("id"), str)
                                           for g in gs) for gs in rules):
        raise AnalysisError("门定义需要 id")
    columns = list(dict.fromkeys(g["id"] for gs in rules for g in gs))
    manifest["plan"] = plan
    with (folder / "statistics.csv").open("w", newline="", encoding="utf-8-sig") as stats, \
            (folder / "events.csv").open("w", newline="", encoding="utf-8-sig") as events:
        counts = csv.DictWriter(stats, fieldnames=["sample_id", "gate_id", "parent_id",
                                                   "count", "parent_count", "pct_parent", "pct_all"])
        counts.writeheader()
        membership = csv.writer(events)
        for i, sample in enumerate(panel.samples):
            config = overrides.get(sample.id, plan["compensation"])
            result = prepare(sample, config, plan.get("transforms", {}),time_axis=clocks.get(sample.id))
            masks = populations(result, rules[i],exclusion=exclusions.get(sample.id))
            record = manifest["samples"][i]
            record["compensation"] = result.compensation
            record["statistics"] = list(statistics(masks, rules[i]))
            for row in record["statistics"]:
                counts.writerow({"sample_id": sample.id, **row})
            if i == 0:
                membership.writerow(["sample_id", "row_index", "All", *columns])
            # Write every original event, including those outside all user gates.
            sid = sample.id
            for start in range(0, len(sample.raw), 16384):
                # Undefined gates are blank, distinct from nonmembers (0).
                stop = min(start+16384, len(sample.raw))
                block = [masks[k][start:stop].astype(np.uint8).tolist() if k in masks
                         else [""]*(stop-start) for k in ("All", *columns)]
                membership.writerows((sid, j, *flags) for j, flags in enumerate(zip(*block), start))
            del result, masks
    return manifest


def run(files, *, output=None, plan=None):
    """No implicit compensation or file writes in inspection mode."""
    if plan is not None and output is None:
        raise AnalysisError("分析需要指定新的结果目录")
    target = Path(output) if output is not None else None
    if target is not None and (target.exists() or target.is_symlink()):
        raise AnalysisError(f"结果目录已存在，未覆盖 {target}")
    panel = align(read_sample(path) for path in files)
    manifest = _describe(panel)
    if target is None:
        return manifest
    target.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=target.parent, prefix=".cytorhytm-") as tmp:
        folder = Path(tmp)
        with (folder / "channels.csv").open("w", newline="", encoding="utf-8-sig") as stream:
            _channels(panel, stream)
        if plan is not None:
            _analyze(panel, manifest, plan, folder)
        (folder / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2, allow_nan=False) + "\n", encoding="utf-8")
        if target.exists() or target.is_symlink():
            raise AnalysisError(f"结果目录已存在，未覆盖 {target}")
        folder.rename(target)
    return manifest

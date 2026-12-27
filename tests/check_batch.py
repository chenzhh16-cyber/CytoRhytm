"""Fixtures and independent event-level checks for the native CYTO_BATCH test."""
import argparse
import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import flowio
import numpy as np

from engine.fcs import read_sample
from examples.make_workbench import create


def prepare(folder):
    folder.mkdir(parents=True, exist_ok=False)
    with TemporaryDirectory() as tmp:
        demo = create(Path(tmp) / "demo")
        sources = [read_sample(path) for path in sorted(demo.parent.glob("*.fcs"))]
        for i in range(12):
            source = sources[i % 2]
            with (folder / f"Tube {i+1:02d}.fcs").open("xb") as stream:
                flowio.create_fcs(stream, source.raw[:48000-i*111].ravel(),
                                  list(source.detectors), [c.marker for c in source.channels])


def verify(folder):
    project = json.loads((folder / "Batch.cytorhytm").read_text())
    with (folder / "statistics.csv").open(encoding="utf-8-sig", newline="") as stream:
        rows = list(csv.DictReader(stream))
    valid = absent = total = 0
    assert len(project["paths"]) == 12
    assert project["residual"]["matrix"][0][1] > 0
    for index, path in enumerate(project["paths"]):
        sample = read_sample(Path(path))
        arr = sample.acquired
        total += len(arr)
        x, y = [arr[:, sample.detectors.index(a)] for a in ["FSC-A","SSC-A"]]
        masks = {"All": np.ones(len(arr),dtype=bool), "Cells": (x >= 10000) & (x <= 55000)}
        if index == 1:
            masks.update(Q1=(x < 59000) & (y >= 41000), Q2=(x >= 59000) & (y >= 41000),
                         Q3=(x >= 59000) & (y < 41000), Q4=(x < 59000) & (y < 41000))
        detectors = project["residual"]["detectors"]
        adjusted = arr[:, [sample.detectors.index(v) for v in detectors]]
        # The test drags one off-diagonal element. Its solution needs no matrix library.
        adjusted[:,1] -= adjusted[:,0] * project["residual"]["matrix"][0][1]
        seen = set()
        for row in rows:
            if row["sample"] != sample.name:
                continue
            seen.add((row["population"],row["channel"]))
            if row["population"] not in masks:
                assert row["status"] == "missing" and not row["count"] and not row["median"]
                absent += 1
                continue
            a, b = masks[row["population"]], masks["Cells"]
            values = adjusted[a, detectors.index(row["channel"])]
            intersection = int((a & b).sum())
            assert int(row["count"]) == len(values) and int(row["intersection"]) == intersection
            assert row["strategy"] == ("independent" if index == 1 else "shared")
            actual = [float(row[k]) for k in ["mean","median","percentile",
                      "intersection_pct_of_target","intersection_pct_of_reference"]]
            expected = [values.mean(), np.median(values), np.percentile(values,95),
                        100*intersection/a.sum(), 100*intersection/b.sum()]
            np.testing.assert_allclose(actual,expected,atol=1e-10,rtol=1e-10)
            valid += 1
        assert len(seen) == 42
    assert valid == 196 and absent == 308 and len(rows) == valid + absent
    print(f"{total:,} events, {valid} measurements and {absent} missing-gate rows verified")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare","verify"))
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    (prepare if args.action == "prepare" else verify)(args.folder)

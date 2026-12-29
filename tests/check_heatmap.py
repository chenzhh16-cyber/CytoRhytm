"""Check CYTO_HEATMAP tables against the original measurements in the two-tube demo."""
import base64
import csv
from pathlib import Path
import sys

import flowio
from flowutils import transforms
import numpy as np

if __package__:
    from .native_project import load
else:
    from native_project import load


def by_marker(values):
    scaled = np.arcsinh(np.maximum(values, 0) / 150)
    peak = scaled.max(axis=0)
    return np.divide(scaled, peak, out=np.zeros_like(scaled), where=peak > 0)


def check(folder):
    project = load(folder / "Thresholds.cytorhytm")
    run = next(r for r in project["clusterRuns"] if r["id"] == project["selectedCluster"])
    options = run["report"]["options"]
    markers = options["markers"]
    assert options["transform"] == "logicle" and project["mode"] == "already"
    assert run["heatmapSettings"] == {"scale": "background", "thresholds": {markers[0]: 100}}
    ids = np.frombuffer(base64.b64decode(run["report"]["result"]["assignments"]), "<u4").reshape(-1, 3)
    raw = np.empty((len(ids), len(markers)))
    for i, path in enumerate(project["paths"]):
        tube = flowio.FlowData(path)
        columns = {v["pnn"]: j-1 for j, v in tube.channels.items()}
        rows = ids[:, 0] == i
        raw[rows] = tube.as_array(preprocess=False)[ids[rows, 1]][:, [columns[m] for m in markers]]

    def medians(values):
        return np.asarray([np.median(values[ids[:, 2] == j], axis=0) for j in range(options["k"])])

    linear = medians(raw)
    adjusted = linear.copy()
    adjusted[:, 0] -= 100
    events = transforms.logicle(raw, list(range(len(markers))), t=262144, m=4.5, w=0.5, a=0).astype("f4")
    low, high = np.percentile(events, [1, 99], axis=0)
    percentiles = np.clip((medians(events)-low)/(high-low), 0, 1)
    for filename, values in [("medians.tsv", linear), ("relative.csv", by_marker(linear)),
                             ("background.csv", by_marker(adjusted)), ("percentiles.csv", percentiles)]:
        with (folder/filename).open(encoding="utf-8-sig", newline="") as stream:
            header, *rows = csv.reader(stream, delimiter="\t" if filename.endswith(".tsv") else ",")
        assert all(m in h for m, h in zip(markers, header[1:], strict=True))
        assert [row[0] for row in rows] == ["M4", "M3"]
        actual = np.array([row[1:] for row in rows], dtype=float)
        np.testing.assert_allclose(actual, values[[3, 2]], rtol=1e-12)
    print(f"{folder.name}: pooled medians and all three color scales verified from {len(ids)} events")


if __name__ == "__main__":
    for arg in sys.argv[1:]:
        check(Path(arg))

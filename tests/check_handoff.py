"""Compare CYTO_HANDOFF=1 BridgeTest output with the original event and result files."""
import csv
import gzip
import json
from pathlib import Path
import subprocess
import sys

import numpy as np


def verify(root):
    bundle = root / "R Python"
    subprocess.run([sys.executable, "-X", "utf8", bundle / "import.py"], check=True)
    subprocess.run(["Rscript", "--vanilla", bundle / "import.R"], check=True)
    meta = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
    ids = [s["sample_id"] for s in meta["samples"]]
    keys = np.fromfile(root / "keys.u32", dtype="<u4").reshape(-1, 2)
    points = np.fromfile(root / "xy.f32", dtype="<f4").reshape(-1, 2)
    labels = np.memmap(root / "labels.u32", mode="r", dtype="<u4").reshape(-1, 3)
    assert len(keys) == len(points) == meta["handoff"]["umap"]["details"]["count"]
    assert not meta["handoff"]["omitted"]
    positions = {(ids[i], str(row)): xy for (i, row), xy in zip(keys, points)}
    assert len(positions) == len(keys)
    with (root / "CSV/events.csv").open(encoding="utf-8-sig", newline="") as ref, \
            gzip.open(bundle / "events.csv.gz", "rt", encoding="utf-8", newline="") as file:
        raw, merged = csv.reader(ref), csv.reader(file)
        header = next(raw)
        assert next(merged) == header[:3] + ["gate:" + n for n in header[3:]] + ["umap_1", "umap_2", "cluster"]
        for original, exported, (tube, row, label) in zip(raw, merged, labels, strict=True):
            assert exported[:-3] == original
            assert exported[:2] == [ids[tube], str(row)] and exported[-1] == f"C{int(label)+1}"
            xy = positions.pop(tuple(original[:2]), None)
            if xy is None:
                assert exported[-3:-1] == ["", ""]
            else:
                assert np.array_equal(xy, np.asarray(exported[-3:-1], dtype="<f4"))
    assert not positions
    print(f"{len(labels):,} original rows and labels, {len(header)-3} gates, {len(keys):,} UMAP points match")


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve())

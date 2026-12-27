"""Pack only display coordinates and labels from the two synthetic demo tubes."""
import base64
import csv
import hashlib
from pathlib import Path
import sys

import flowio
import numpy as np

hashes = ["740b8d2587929a974495e0e5ad1afb90b947939d17a981450cf2f88d38c68b3e",
          "500d074b047f8cb93b9e1e30cb4f9258f53cbde7bea08ade6c1d2db23011f619"]


def export(folder, umap):
    original = []
    for tube, digest in zip("AB", hashes):
        path = folder / f"Tube {tube}.fcs"
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError("Only the original example tubes may be published")
        data = flowio.FlowData(str(path))
        channels = [c["pnn"] for c in data.channels.values()]
        original.append(np.reshape(data.events, (-1, len(channels)))[:, [channels.index(n) for n in ("FSC-A", "SSC-A")]])
    groups = [[], []]
    runs = set()
    with umap.open(encoding="utf-8-sig") as src:
        for r in csv.DictReader(src):
            tube = ["s_" + h[:20] for h in hashes].index(r["sample_id"])
            runs.add((r["run_id"], r["cluster_run_id"]))
            scatter = original[tube][int(r["row_index"])]
            cluster = ("C1", "C2", "C3", "C4").index(r["cluster"])
            groups[tube].append([float(r["umap_1"]), float(r["umap_2"]), *scatter, cluster + tube * 4])
    if len(runs) != 1 or list(map(len, groups)) != [50000, 50000]:
        raise ValueError("Expected a single joint preview of 100,000 events")
    rng = np.random.default_rng(304)
    events = np.vstack([np.array(g)[rng.choice(len(g), 6000, replace=False)] for g in groups])
    # Fit the display bounds just once so switching tubes never moves an event.
    coords = events[:, :4]
    coords -= coords.min(axis=0)
    coords[:, :2] /= coords[:, :2].max()
    coords[:, 2:] /= coords[:, 2:].max(axis=0)
    coords += (1 - coords.max(axis=0)) / 2
    coords[:] = np.rint(255 * coords)
    packed = base64.b64encode(events.astype("uint8").tobytes()).decode()
    path = Path(__file__).parent / "cytorhytm/js/events.js"
    path.write_text(f'// Synthetic UMAP x/y, FSC/SSC, cluster + 4 * tube. See website/demo.py.\nwindow.CYTO_EVENTS = "{packed}";\n')


if __name__ == "__main__":
    export(*map(Path, sys.argv[1:]))

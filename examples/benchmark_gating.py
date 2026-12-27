"""Run python -m examples.benchmark_gating on each revision from the project root.

Synthetic events only. Measures warm engine requests, including regeneration
of plot coordinates. Excludes Swift, Metal and time spent reading the results.
"""
from array import array
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter

import flowio
import numpy as np

from engine.desktop import Session


def project(root):
    names = ["FSC-A", "SSC-A"] + [f"M{i}-A" for i in range(1, 39)]
    rng = np.random.default_rng(700100)
    paths, fingerprints = [], []
    for i in range(4):
        path = root / f"synthetic{i}.fcs"
        data = array("f")
        for _ in range(10):
            block = rng.standard_normal((25000, 40), dtype="float32")
            block[:, :2] = block[:, :2] * 17000 + 55000
            block[:, 2:] = block[:, 2:] * 4000 + 3000
            data.frombytes(block.tobytes())
        with path.open("xb") as out:
            flowio.create_fcs(out, data, names)
        paths.append(str(path))
        fingerprints.append(sha256(path.read_bytes()).hexdigest())

    gates = [dict(id="root", kind="rectangle", x=names[0], y=names[1],
                  bounds=[10000, 90000, 8000, 100000], parent="All")]
    for k in range(19):
        gates.append(dict(id=f"g{k}", kind="rectangle", x=names[2 + 2*k % 12], y=names[3 + 2*k % 12],
                          bounds=[.03 + .009*k, 1., .09 + .012*k, 1.], parent="root" if k < 10 else f"g{k-10}"))
    leaf = gates[-1]
    return dict(schema=3, paths=paths, fingerprints=fingerprints, mode="unmixed", selected=0,
                focus=leaf["parent"], x=leaf["x"], y=leaf["y"], gates=gates,
                scales={name: "linear" if i < 2 else "logicle" for i, name in enumerate(names)})


def benchmark(root):
    initial = project(root)
    session = Session(root)
    for case in ("unchanged", "shared", "single"):
        session.execute("render", deepcopy(initial))
        times, digest = [], sha256()
        for j in range(5):
            doc = deepcopy(initial)
            gates = doc["gates"]
            if case == "single":
                gates = deepcopy(gates)
                doc["tubeGates"] = {doc["fingerprints"][0]: {"gates": gates}}
            if case != "unchanged":
                gates[-1]["bounds"][0] += (j % 2 + 1) * .08
            start = perf_counter()
            reply = session.execute("render", doc)
            times.append(1000 * (perf_counter() - start))

            # Include every membership, even for samples outside the viewport.
            for sample, masks in zip(reply["samples"], session.masks, strict=True):
                digest.update(json.dumps(sample["stats"], sort_keys=True).encode())
                for mask in masks.values():
                    digest.update(mask)
            digest.update((root / "points.f32").read_bytes())
        print(f"{case:10} median {median(times):8.2f} ms   results {digest.hexdigest()}", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        benchmark(Path(tmp))

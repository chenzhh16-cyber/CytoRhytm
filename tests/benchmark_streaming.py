"""Run with python -m tests.benchmark_streaming [gather|flowsom] [event count]."""
import hashlib
import json
from pathlib import Path
import resource
import sys
from tempfile import TemporaryDirectory
from time import perf_counter
from types import SimpleNamespace

import numpy as np

from engine.cache import Masks
from engine.clustering import cluster
from engine.desktop import Session
from engine.reduction import gather, select_rows
from engine.som import kernel


def benchmark(folder, mode, count):
    rng = np.random.default_rng(42)
    features = [f"signal{i}" for i in range(12)]
    sample = SimpleNamespace(detectors=features, channels=[
        SimpleNamespace(detector=name, role="signal") for name in features])
    values = rng.standard_normal((count, len(features)))
    values *= 1200
    values += 800
    s = Session(folder)
    s.panel = SimpleNamespace(samples=[sample], detectors=features)
    s.prepared = [SimpleNamespace(sample=sample, corrected=values)]
    mask = Masks(count)
    mask.add("All", np.ones(count, bool))
    s.masks = [mask]
    s.cache_columns()
    opts = dict(indices=[0], parent="All", limit=0, perTube=3333, features=features,
                algorithm="flowsom", side=10, k=10, epochs=10, seed=42)
    keys, _ = select_rows(s, opts)
    native = bool(kernel())
    start = perf_counter()
    if mode == "gather":
        data = gather(s, keys, features)
    elif mode == "flowsom":
        report = cluster(s, opts)
    else:
        raise ValueError(mode)
    seconds = perf_counter() - start
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    print(mode, count, "native SOM", native, f"{seconds:.4f}s",
          f"{peak/(2**20 if sys.platform == 'darwin' else 1024):.1f} MiB peak RSS")
    if mode == "gather":
        print(hashlib.sha256(data).hexdigest())
    else:
        for name in ("clusters.u32", "nodes.u16", "distance.f32"):
            with (folder/name).open("rb") as f:
                print(name, hashlib.file_digest(f, "sha256").hexdigest())
        print("summaries", hashlib.sha256(json.dumps(report, sort_keys=True).encode()).hexdigest())


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        benchmark(Path(tmp), sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 1_000_000)

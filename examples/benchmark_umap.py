"""Time the desktop worker's UMAP fit on two synthetic FCS files.

From the repository root, run python -m examples.benchmark_umap in the MLX
environment. Each measurement is the worker's synchronized fit time in seconds.
"""

import json
import platform
from importlib.metadata import version
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory

from engine.desktop import PROTOCOL, Session
from examples.make_workbench import create


def main():
    print(f"macOS {platform.mac_ver()[0]} ({platform.machine()}), Python {platform.python_version()}")
    print(", ".join(f"{name} {version(name)}" for name in ("numpy", "mlx", "mlx-metal", "mlx-vis")))
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        project = json.loads(create(root / "demo").read_text())
        session = Session(root)
        channels = "Blue-A Red-A Violet-A Orange-A Green-A Yellow-A".split()

        def fit(n):
            options = dict(indices=[0, 1], parent="All", features=channels, limit=n)
            run = session.dispatch(dict(protocol=PROTOCOL, command="umap", project=project, options=options))
            if (run["count"], run["available"]) != (n, 116000):
                raise ValueError("Unexpected event counts for the two-tube demo")
            if (run["neighbors"], run["epochs"], run["minDist"], run["seed"]) != (15, 200, 0.1, 42):
                raise ValueError("UMAP defaults differ from the published benchmark")
            return run["seconds"]

        print("Warming up on 10,000 events...", flush=True)
        fit(10000)
        sizes = [10000, 50000, 100000, 116000]
        times = {n: [] for n in sizes}
        for i in range(3):
            # Rotate the starting size so the largest fit does not always run last.
            for n in sizes[i:] + sizes[:i]:
                times[n].append(fit(n))
            print(f"Round {i + 1} of 3 complete", flush=True)

        print("Events   Run 1 (s)   Run 2 (s)   Run 3 (s)   Median (s)")
        for n, runs in times.items():
            print(f"{n:6d}" + "".join(f"{s:12.3f}" for s in [*runs, median(runs)]))


if __name__ == "__main__":
    main()

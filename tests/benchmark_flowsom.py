"""Compare FlowSOM with installed R and optional Python references on identical input.

Run as python -m tests.benchmark_flowsom FCS_DIRECTORY [PYTHON_WITH_FLOWSOM].
Only use on public samples. Intermediate matrices stay in a temporary directory.
"""
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter
import subprocess
import sys

import numpy as np
from scipy.cluster.hierarchy import cut_tree, linkage

from engine import desktop, reduction, clustering as cl, som
from engine.consensus import consensus


def prepare(folder, out):
    paths = sorted(folder.glob("*.fcs"))[:6]
    session = desktop.Session(out)
    session.execute("render", dict(schema=3, paths=list(map(str, paths)), fingerprints=[],
                    selected=0, mode="already", gates=[], focus="All", scales={}, x="FSC-A", y="SSC-A"))
    names = [c.detector for c in session.panel.samples[0].channels if c.role == "signal"]
    opts = dict(indices=list(range(len(paths))), features=names, parent="All", kind="clusters",
                algorithm="flowsom", side=10, k=10, epochs=10, limit=30000, seed=42)
    keys, n = reduction.select_rows(session, opts)
    x = reduction.gather(session, keys, names)
    assert len(x) == 30000 and x.dtype == np.float32
    mu, sd = x.mean(axis=0, dtype=float), x.std(axis=0, dtype=float)
    cl._scale(x, mu, sd)
    x.tofile(out/"train.bin")
    all_keys, _ = reduction.select_rows(session, dict(opts, limit=0))
    with (out/"all.bin").open("wb") as f:
        for i in range(0, n, cl.BLOCK):
            block = reduction.gather(session, all_keys[i:i+cl.BLOCK], names)
            cl._scale(block, mu, sd)
            block.tofile(f)
    print("Samples", [p.name for p in paths], n, x.shape, "Metal", bool(som.metal()))
    return session, opts, x, all_keys


def ari(a, b):
    return cl._ari(np.bincount(10*a.astype(int)+b, minlength=100).reshape(10, 10))


def benchmark(folder, out, python):
    session, opts, x, keys = prepare(folder, out)
    d = x.shape[1]
    subprocess.run(["Rscript", "--vanilla", Path(__file__).with_name("flowsom_reference.R").resolve(), str(d)],
                   cwd=out, check=True)
    if python:
        subprocess.run([python, "-c", PYTHON_REFERENCE, str(d)], cwd=out, check=True)
    assert som.kernel(), "Build the native SOM library first"
    for seed in (42, 42, 43, 44):
        nodes = np.fromfile(out/f"train-nodes{seed}", dtype=np.int32)
        codes = np.fromfile(out/f"codes{seed}").reshape(100, d)
        for k in (3, 10, 20):
            ref = np.fromfile(out/f"group{seed}-{k}", dtype=np.int32)
            t = perf_counter()
            labels = consensus(codes, k, seed)
            print("Consensus", seed, k, perf_counter()-t, "differences", np.sum(labels != ref))
            np.testing.assert_array_equal(labels, ref)
        expected = np.fromfile(out/f"group{seed}-10", dtype=np.int32)[nodes]
        if python:
            py = np.load(out/f"python{seed}.npy")
            py_codes = np.load(out/f"py-codes{seed}.npy")
            quick = cut_tree(linkage(py_codes, method="average"), n_clusters=[10])[:, 0]
            print("Python vs fast, fixed nodes", ari(quick, np.load(out/f"py-groups{seed}.npy")))
        for mode in ("standard", "fast"):
            settings = cl.ClusterInput(None, x, np.arange(len(x)), (), 10, 10, seed, 10, meta_mode=mode)
            t = perf_counter()
            p = cl.flowsom(settings)
            print("Fit+map+meta", seed, mode, perf_counter()-t, "ARI vs R", ari(p.labels, expected),
                  "vs Python", ari(p.labels, py) if python else None)
            if mode == "standard":
                print("Max prototype difference", np.max(np.abs(p.codes-codes)))
                np.testing.assert_array_equal(p.nodes, nodes)
                np.testing.assert_array_equal(p.labels, expected)

    nodes = np.fromfile(out/"all-nodes", dtype="<u2")
    expected = np.fromfile(out/"group42-10", dtype=np.int32)[nodes]
    values = np.memmap(out/"all.bin", dtype=np.float32, mode="r", shape=(len(keys), d))
    codes = np.fromfile(out/"codes42").reshape(100, d)
    duration = 0
    for i in range(0, len(keys), cl.BLOCK):
        block = np.array(values[i:i+cl.BLOCK])
        t = perf_counter()
        found, _ = cl.nearest(block, codes)
        duration += perf_counter()-t
        np.testing.assert_array_equal(found, nodes[i:i+len(block)])
    print("Full mapping", duration)
    for mode in ("standard", "fast", "fast", "standard", "standard", "fast"):
        start = perf_counter()
        cl.cluster(session, dict(opts, metaMode=mode))
        elapsed = perf_counter()-start
        rows = np.fromfile(out/"clusters.u32", dtype="<u4").reshape(-1, 3)
        np.testing.assert_array_equal(rows[:, :2], keys)
        print("Full report", mode, elapsed, len(rows), "ARI vs R", ari(rows[:, 2], expected),
              "differences", np.sum(rows[:, 2] != expected))
        if mode == "standard":
            np.testing.assert_array_equal(rows[:, 2], expected)
            np.testing.assert_array_equal(np.fromfile(out/"nodes.u16", dtype="<u2"), nodes)


PYTHON_REFERENCE = """
from flowsom.models import FlowSOMEstimator, ConsensusCluster
from unittest.mock import patch
from time import perf_counter
from importlib.metadata import version
import numpy as np
import sys
print('Python flowsom', version('flowsom'))
x=np.fromfile('train.bin',dtype=np.float32).reshape(-1,int(sys.argv[1])).astype(float)
with patch.object(ConsensusCluster, '_internal_resample', side_effect=AssertionError):
    for seed in (42,42,43,44):
        start=perf_counter()
        m=FlowSOMEstimator(xdim=10,ydim=10,seed=seed,rlen=10,n_clusters=10)
        groups=m.fit_predict(x)
        print('Python fit+map+meta',seed,perf_counter()-start)
        np.save(f'python{seed}.npy',groups)
        np.save(f'py-codes{seed}.npy',m.codes)
        np.save(f'py-groups{seed}.npy',m._y_codes)
"""


if __name__ == "__main__":
    with TemporaryDirectory() as temp:
        benchmark(Path(sys.argv[1]), Path(temp), sys.argv[2] if len(sys.argv) > 2 else None)

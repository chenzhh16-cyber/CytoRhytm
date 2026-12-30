"""Exercise the packaged worker with local FCS. No source rows leave this machine."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import perf_counter

import numpy as np

from engine import reduction
from engine.desktop import Session


def verify(worker, mode, limit, files):
    worker = Path(worker).absolute()
    files = [str(Path(f).absolute()) for f in files]
    # Match Bridge.connect: stable code location, isolated per-process data.
    with TemporaryDirectory() as tmp, subprocess.Popen(
        [worker, tmp], cwd=worker.parent, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
    ) as process:
        root = Path(tmp)
        doc = dict(schema=2, paths=files, fingerprints=[], selected=0, mode=mode,
                   gates=[], focus="All", scales={}, x="", y="")
        ref = Session(root)
        frame = ref.execute("render", doc)
        doc["fingerprints"] = [s["sha"] for s in frame["samples"]]
        names = [c["name"] for c in frame["channels"] if c["role"] == "signal"]
        def request(cmd, opts):
            req = dict(protocol=2, serial=1, project=doc, options=opts, color=opts.get("color"), command=cmd)
            req["analysisProgress"] = cmd == "umap"
            print(json.dumps(req), file=process.stdin, flush=True)
            progress = []
            while True:
                reply = json.loads(process.stdout.readline())
                assert "error" not in reply, reply.get("error")
                assert reply["serial"] == req["serial"] and reply["protocol"] == 2
                if "progress" not in reply:
                    break
                progress.append(reply["progress"])
            if cmd == "umap":
                assert progress[-3:] == [dict(stage=s) for s in ("umapInit", "umapFit", "write")], progress
            return reply

        opts = dict(indices=list(range(len(files))), features=names, limit=limit, parent="All")
        started = perf_counter()
        fit = request("umap", opts)
        print("UMAP request (s)", round(perf_counter() - started, 3), flush=True)
        assert fit["backend"] == "umap-learn-0.6.1-adam-v1"
        assert fit["optimizer"] == "adam" and fit["init"] == "recursive"
        assert fit["compatibilityLayout"] is False and fit["metric"] == "euclidean"
        assert fit["learningRate"] == 1 and fit["seed"] == 42 and 1 <= fit["nJobs"] <= 10
        print(fit, "features", len(names), flush=True)
        xy = np.fromfile(root/"umap.f32", dtype="<f4").reshape(-1, 2)
        keys = np.fromfile(root/"keys.u32", dtype="<u4").reshape(-1, 2)
        total = sum(len(p.corrected) for p in ref.prepared)
        assert len(keys) == len(xy) == (min(limit, total) if limit else total) == fit["count"]
        assert len(np.unique(keys, axis=0)) == len(keys) and np.isfinite(xy).all()
        # Bound the cost of the independent fit when checking large local datasets.
        if len(xy) <= 10000:
            import umap
            expected_keys, _ = reduction.select_rows(ref, opts)
            np.testing.assert_array_equal(keys, expected_keys)
            values = reduction.gather(ref, expected_keys, names)
            std = values.std(axis=0, dtype=np.float64)
            values -= values.mean(axis=0, dtype=np.float64)
            values /= np.where(std > 0, std, 1)
            values.setflags(write=False)
            model = umap.UMAP(n_neighbors=15, n_epochs=200, min_dist=.1, random_state=42,
                              n_jobs=fit["nJobs"], compatibility_layout=False, optimizer="adam")
            np.testing.assert_array_equal(xy, model.fit_transform(values))
            print("Official UMAP coordinates match exactly", flush=True)
        lo, hi = np.quantile(xy, [.25, .75], axis=0)
        pick = ((xy >= lo) & (xy <= hi)).all(axis=1)
        assert 0 < pick.sum() < len(pick)
        # Compare original rows, an independent 1-D gate, and the round trip of a UMAP box.
        x, y = doc["x"], doc["y"]
        a = frame["axes"][0]
        bounds = np.array([.1, .55]) * (a["high"]-a["low"]) + a["low"]
        doc.update(gates=[dict(id="check", kind="rangeX", parent="All", x=x, y=y, bounds=bounds.tolist())],
                   focus="check")
        axes = request("link", dict(color=names[0]))["limits"]
        data = np.fromfile(root/"linked.f32", dtype="<f4").reshape(-1, 4)
        for i, sample in enumerate(ref.prepared):
            group = keys[:, 0] == i
            rows = keys[group, 1]
            mask = np.zeros(len(sample.corrected), dtype=bool)
            mask[rows[pick[group]]] = True
            np.testing.assert_array_equal(mask[rows], pick[group])
            for j, name in enumerate([x, y]):
                col = sample.corrected[:, sample.sample.detectors.index(name)]
                low, high = axes[j]
                np.testing.assert_allclose(data[group, j], (col[rows]-low)/(high-low), atol=2e-6)
                if j == 0:
                    inside = (col >= bounds[0]) & (col <= bounds[1])
                    np.testing.assert_array_equal(data[group, 3], inside[rows])
            print("Tube", i+1, "checked", len(rows), "selected", mask.sum())
        print("Mismatches 0")
        process.stdin.close()


if __name__ == "__main__":
    verify(sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4:])

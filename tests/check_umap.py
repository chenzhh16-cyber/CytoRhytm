"""Exercise the packaged worker with local FCS. No source rows leave this machine."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

import numpy as np

from engine.desktop import Session


def verify(worker, mode, limit, files):
    with TemporaryDirectory() as tmp, subprocess.Popen(
        [worker, tmp], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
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
            print(json.dumps(req), file=process.stdin, flush=True)
            reply = json.loads(process.stdout.readline())
            assert "error" not in reply, reply.get("error")
            return reply

        fit = request("umap", dict(indices=list(range(len(files))), features=names, limit=limit, parent="All"))
        print(fit, "features", len(names), flush=True)
        xy = np.fromfile(root/"umap.f32", dtype="<f4").reshape(-1, 2)
        keys = np.fromfile(root/"keys.u32", dtype="<u4").reshape(-1, 2)
        total = sum(len(p.corrected) for p in ref.prepared)
        assert len(keys) == len(xy) == (min(limit, total) if limit else total) == fit["count"]
        assert len(np.unique(keys, axis=0)) == len(keys) and np.isfinite(xy).all()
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

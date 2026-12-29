"""Independently check native CYTO_POPULATION outputs from the two synthetic tubes."""
import base64
import csv
import sys
from collections import Counter
from pathlib import Path

import flowio
import numpy as np

if __package__:
    from .native_project import load
else:
    from native_project import load


def buffer(record, key, dtype="<u4"):
    return np.frombuffer(base64.b64decode(record[key], validate=True), dtype=dtype)


def check(folder):
    project = load(folder / "Analysis.cytorhytm")
    original, recut, local = project["clusterRuns"]
    a, b, child = (run["report"]["result"] for run in (original, recut, local))
    ids, changed, subset = (buffer(r, "assignments").reshape(-1, 3) for r in (a, b, child))
    nodes = buffer(a, "nodes", "<u2")
    np.testing.assert_array_equal(ids[:, :2], changed[:, :2])
    np.testing.assert_array_equal(nodes, buffer(b, "nodes", "<u2"))
    np.testing.assert_array_equal(np.asarray(a["nodeGroups"])[nodes], ids[:, 2])
    np.testing.assert_array_equal(np.asarray(b["nodeGroups"])[nodes], changed[:, 2])
    assert len(ids) == 116000 and a["training"] == b["training"] == 40000
    # This demo uses already compensated linear FCS values. Read each detector
    # by name in the source file, including the permuted channels in tube B.
    tubes = [flowio.FlowData(path) for path in project["paths"]]
    data = [tube.as_array(preprocess=False).astype(np.float64) for tube in tubes]
    columns = [{c["pnn"]: i-1 for i,c in tube.channels.items()} for tube in tubes]
    for run, assignments in zip((original, recut, local), (ids, changed, subset)):
        options = run["report"]["options"]
        markers = options.get("markers", options["features"])
        values = np.vstack([x[assignments[assignments[:,0] == i,1]][:,[columns[i][m] for m in markers]]
                            for i,x in enumerate(data)])
        medians = run["report"]["result"]["markerMedians"]
        assert len(medians) == options["k"]
        for j,row in enumerate(medians):
            members = values[assignments[:,2] == j]
            np.testing.assert_array_equal(row, np.median(members,axis=0) if len(members) else [])
    joined = ids[:, 2] < 2
    np.testing.assert_array_equal(ids[joined, :2], subset[:, :2])
    gate = next(g for g in project["gates"] if g["id"] == "Joined")
    for i, sha in enumerate(project["fingerprints"]):
        flags = np.unpackbits(buffer(gate["members"], sha, "u1"), bitorder="little")
        np.testing.assert_array_equal(flags, joined[ids[:, 0] == i])

    embedding = project["embeddings"][0]
    keys = buffer(embedding, "keys").reshape(-1, 2)
    np.testing.assert_array_equal(np.bincount(keys[:, 0]), [9000, 11000])
    assert embedding["options"]["tubeLimits"] == [9000, 11000]
    assert embedding["options"]["negativeSampleRate"] == 4

    distances = buffer(a, "distances", "<f4")
    counts = Counter()
    sample_ids = ["s_" + sha[:20] for sha in project["fingerprints"]]
    with (folder / "som.csv").open(newline="", encoding="utf-8") as stream:
        for i, row in enumerate(csv.DictReader(stream)):
            tube, index, group = map(int, ids[i])
            assert row["sample_id"] == sample_ids[tube] and int(row["row_index"]) == index
            assert row["cluster"] == f"M{group+1}" and int(row["som_node"]) == int(nodes[i])+1
            assert row["run_id"] == original["id"] and np.float32(row["distance"]) == distances[i]
            counts[row["sample_id"], row["cluster"]] += 1
    assert sum(counts.values()) == len(ids)
    with (folder / "summary.csv").open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            assert None not in row and int(row["training_n"]) == 40000
            assert counts.pop((row["sample_id"], row["cluster"]), 0) == int(row["count"])
    assert not counts
    print(f"{len(ids)} labels, {len(keys)} UMAP rows, {len(subset)} merged events, SOM nodes and recut verified")


if __name__ == "__main__":
    check(Path(sys.argv[1]))

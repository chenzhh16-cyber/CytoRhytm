"""Check native CSV exports from the synthetic CYTO_EXPLORE window test."""
import csv
from collections import Counter
from pathlib import Path
import sys

import numpy as np

from engine.fcs import read_sample


def check(inputs, outputs):
    def rows(name):
        with (outputs / (name + ".csv")).open(encoding="utf-8", newline="") as stream:
            for row in csv.DictReader(stream):
                assert None not in row and None not in row.values()
                yield row

    samples = {s.id:s for s in map(read_sample, sorted(inputs.glob("*.fcs")))}
    assert len(samples) == 2
    labels = {}
    counts = Counter()
    for row in rows("labels"):
        sample = samples[row["sample_id"]]
        idx = int(row["row_index"])
        assert row["sample"] == sample.name and 0 <= idx < len(sample.raw)
        key = sample.id, idx
        assert key not in labels
        labels[key] = row["cluster"]
        counts[sample.id,row["cluster"]] += 1
    assert len(labels) == sum(len(s.raw) for s in samples.values()) == 116000
    assert len(counts) == 8
    for row in rows("clusters"):
        key = row["sample_id"], row["cluster"]
        assert counts.pop(key) == int(row["count"])
    assert not counts
    for row in rows("statistics"):
        sample = samples[row["sample_id"]]
        values = sample.raw[:,sample.detectors.index(row["channel"])]
        assert int(row["count"]) == len(values)
        np.testing.assert_allclose([float(row["mean"]),float(row["median"])],
                                   [np.mean(values,dtype=np.float64),np.median(values)])
    for row in rows("cycle"):
        assert row["fit_status"] == "estimated"
        np.testing.assert_allclose(sum(float(row[key]) for key in ["g0_g1_pct","s_pct","g2_m_pct"]),100)
    together = {}
    for row in rows("umap"):
        key = row["sample_id"],int(row["row_index"])
        assert key not in together and row["cluster"] == labels[key] and row["mode"] == "preview"
        together[key] = row["umap_1"], row["umap_2"]
    assert len(together) == 100000
    solo = set()
    for row in rows("b"):
        key = row["sample_id"],int(row["row_index"])
        assert row["sample"] == "Tube B.fcs" and together[key] == (row["umap_1"], row["umap_2"])
        assert row["cluster"] == labels[key]
        solo.add(key)
    assert len(solo) == 50000
    print("116,000 labels, 100,000 joint coordinates, 50,000 single-tube coordinates and summaries verified")


if __name__ == "__main__":
    check(Path(sys.argv[1]),Path(sys.argv[2]))

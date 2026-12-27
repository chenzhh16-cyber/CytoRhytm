"""Write two tiny, synthetic, column-permuted FCS files for the CLI walkthrough."""
from argparse import ArgumentParser
from pathlib import Path

import flowio
import numpy as np

DETECTORS = ("FSC-A", "SSC-A", "FITC-A", "PE-A", "Time")
MARKERS = ("", "", "CD4", "CD8", "")
# Values before mixing. All entries and mixing coefficients are binary-exact.
TRUTH = np.array([
    [10, 20, -8, 16, 10],
    [20, 20,  0,  0, 20],
    [30, 20, 16, -8, 30],
    [40, 20, 16, 16, 40],
    [50, 30, -8, -8, 50],
    [60, 20, -8, 16, 60],
], dtype=float)
SPILL = "2,PE-A,FITC-A,1,0.25,0.125,1"


def create(folder):
    folder.mkdir(parents=True, exist_ok=False)
    raw = TRUTH.copy()
    raw[:, [3, 2]] = raw[:, [3, 2]] @ np.array([[1, .25], [.125, 1]])
    for name, order in (("a", [0, 1, 2, 3, 4]), ("b", [3, 4, 1, 2, 0])):
        with (folder / (name + ".fcs")).open("xb") as stream:
            flowio.create_fcs(stream, raw[:, order].ravel(), [DETECTORS[j] for j in order],
                              [MARKERS[j] for j in order],
                              metadata_dict={"spillover": SPILL, "timestep": "0.01"})


if __name__ == "__main__":
    parser = ArgumentParser(description="创建两份已知答案的合成样本")
    parser.add_argument("new_folder", type=Path)
    create(parser.parse_args().new_folder)

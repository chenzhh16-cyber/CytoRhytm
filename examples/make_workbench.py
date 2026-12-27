"""Self-contained two-tube demo. All events and channel names are synthetic."""
import argparse
import hashlib
import json
from pathlib import Path

import flowio
import numpy as np


def create(folder, sizes=(52000, 64000), *, with_time=False):
    folder = Path(folder).resolve()
    folder.mkdir(parents=True,exist_ok=False)
    rng = np.random.default_rng(304)
    paths, hashes = [], []
    names = ["FSC-A","SSC-A","Blue-A","Red-A","Violet-A","Orange-A","Green-A","Yellow-A","DNA-A"]
    markers = ["","","Signal 1","Signal 2","Signal 3","Signal 4","Signal 5","Signal 6","DNA"]
    centers = np.array([[1,0,1,0,0,1],[0,1,0,1,0,0],[0,1,1,0,1,0],[1,0,0,1,1,1]])
    if with_time:
        names.append("Time")
        markers.append("")
    for i, n in enumerate(sizes):
        group = rng.choice(4,n,p=([.35,.30,.20,.15],[.12,.21,.45,.22])[i])
        xy = rng.normal(np.array([[35,44],[75,30],[55,78],[90,65]])[group],[9,12]) * 1000
        signal = centers[group]*rng.lognormal(9,.55,(n,6)) + rng.normal(0,100,(n,6))
        phase = rng.choice(3,n,p=([.65,.20,.15],[.45,.30,.25])[i])
        dna = np.choose(phase,[rng.normal(50000,2150,n),rng.uniform(50000,100000,n)+rng.normal(0,2600,n),
                              rng.normal(100000,3500,n)])
        values = np.column_stack([xy,signal,dna]).astype("<f4")
        metadata = {}
        if with_time:
            # Simulated acquisition-rate change and a signal shift for the cleaning demo.
            row = np.arange(n)
            shift = (row >= n*.36) & (row < n*.43)
            values[shift,0] *= .35
            ticks = np.cumsum(np.where(shift,3,1))
            values = np.column_stack([values,ticks]).astype("<f4")
            metadata["timestep"] = "0.001"
        order = np.arange(len(names)) if not i else rng.permutation(len(names))
        path = folder / ("Tube A.fcs" if i == 0 else "Tube B.fcs")
        with path.open("xb") as stream:
            flowio.create_fcs(stream,values[:,order].ravel(),[names[j] for j in order],[markers[j] for j in order],metadata_dict=metadata)
        paths.append(str(path))
        hashes.append(hashlib.sha256(path.read_bytes()).hexdigest())
    project = dict(schema=2,paths=paths,fingerprints=hashes,mode="already",selected=0,focus="All",
                   x="FSC-A",y="SSC-A",density=True,board=[0,1],
                   scales={s:("linear" if s in ("FSC-A","SSC-A","DNA-A","Time") else "logicle") for s in names},
                   gates=[dict(id="Region A",parent="All",kind="rectangle",x="FSC-A",y="SSC-A",
                               bounds=[10000,55000,14000,63000])])
    url = folder / "Two tubes.cytorhytm"
    url.write_text(json.dumps(project,indent=2),encoding="utf8")
    return url


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("new_folder",type=Path)
    parser.add_argument("--with-time",action="store_true",help="Include simulated acquisition time and an unstable interval")
    args = parser.parse_args()
    print(create(args.new_folder,with_time=args.with_time))

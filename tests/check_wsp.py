"""Reproduce the public 8_color_ICS.wsp discrepancy with two or three FCS files.

Run in a separate environment with FlowKit 1.3.2. The desktop app does not
require FlowKit. FlowKit verifies the continuous baseline. The FlowJo files
store only counts, which do not establish event-by-event equivalence.
"""
import argparse
from copy import deepcopy
import csv
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np

from engine.desktop import Session
from engine.wsp import import_workspace, xml


def saved_counts(file):
    result = {}
    for node in xml(file).findall("SampleList/Sample/SampleNode"):
        rows = list(node.iter("Population"))
        assert len(rows) >= 14
        result[node.get("name")] = [int(p.get("count")) for p in rows[:14]]
    return result


def check(file,folder,report=None,paired=None):
    import flowkit as fk
    with TemporaryDirectory() as tmp:
        session = Session(Path(tmp))
        result = import_workspace(session,file,folder)
        doc = result["document"]
        n = len(doc["paths"])
        assert n in (2,3) and len(result["missing"]) == 3-n
        assert result["checked"] == n*14 and not result["warnings"]
        assert len(result["differences"]) == 1 and "E03_009_clean.fcs · CD4+ · WSP 81990 / CytoRhytm 81992" in result["differences"][0]
        assert not doc.get("tubeGates")
        saved = saved_counts(file)
        revised = session.masks
        grid_only = deepcopy(doc)
        del grid_only["wspTime"]
        session.evaluate(grid_only)
        lattice = session.masks
        legacy = deepcopy(grid_only)
        for gate in legacy["gates"]:
            gate.pop("wspGrid",None)
            gate.pop("wspTimeEdge",None)
        session.evaluate(legacy)
        rows = []
        for i,path in enumerate(doc["paths"]):
            sample = Path(path).name
            for j,gate in enumerate(doc["gates"]):
                name = gate["id"]
                before = int(session.masks[i][name].sum())
                after = int(revised[i][name].sum())
                rows.append([sample,name,saved[sample][j],before,int(lattice[i][name].sum()),after,
                             after-saved[sample][j],int(np.count_nonzero(session.masks[i][name] != revised[i][name]))])
        original = [row for row in rows if "_E05_" not in row[0]]
        assert len(original) == 28 and sum(row[2] != row[3] for row in original) == 22
        print("Original mismatches across 28 gates (continuous / grid only / grid + time):",
              [sum(row[2] != row[j] for row in original) for j in (3,4,5)])
        print(f"10.6.2: {len(rows)-1}/{len(rows)} counts match, {result['differences'][0]}")
        other = fk.Workspace(str(file),fcs_samples=doc["paths"],filename_as_id=True)
        other.analyze_samples(use_mp=False)
        total = differences = 0
        for i,path in enumerate(doc["paths"]):
            sample = Path(path).name
            seen = set()
            for name,parent in other.get_gate_ids(sample):
                key = name if name in session.masks[i] else " / ".join([*parent[1:],name])
                observed = session.masks[i][key]
                reference = other.get_gate_membership(sample,name,parent)
                assert observed.shape == reference.shape
                differences += int(np.count_nonzero(observed != reference))
                total += observed.size
                seen.add(key)
            assert seen == set(session.masks[i])-{"All"}
        print(f"FlowKit vs continuous baseline: {differences:,} differences in {total:,} event/gate pairs")
        assert total == 8037974 + (n-2)*285290*14 and differences == 0
        header = ["样本","门","WSP 10.6.2","原连续坐标","仅修正多边形","修正后","与原 WSP 的计数差","前后归属改变事件数"]
        if paired:
            # Additional unsupported branches in 10.8.1 are deliberately excluded.
            for stem,version in [("with_ellipse","10.8.1"),("dot_gate_name","10.10.0")]:
                sibling = paired / f"8_color_ICS_{stem}.wsp"
                comparison = import_workspace(session,sibling,folder)
                assert comparison["checked"] == n*14 and not comparison["differences"]
                other_doc = comparison["document"]
                assert other_doc["paths"] == doc["paths"] and other_doc["wspMatrices"] == doc["wspMatrices"]
                def geometry(gs):
                    return [{k:v for k,v in gate.items() if k not in ("id","parent")} for gate in gs]
                assert geometry(doc["gates"]) == geometry(other_doc["gates"])
                saved_other = saved_counts(sibling)
                header += ["WSP "+version, "按 "+version+" 重算"]
                for k,row in enumerate(rows):
                    counts = list(session.masks[k//14].values())[1:]
                    row.extend([saved_other[row[0]][k%14],int(counts[k%14].sum())])
                    assert row[-1] == row[-2]
                print(f"{version}: {len(rows)}/{len(rows)} comparable counts match")
        if report:
            with report.open("w", encoding="utf-8-sig", newline="") as stream:
                writer = csv.writer(stream)
                writer.writerow(header)
                writer.writerows(rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workspace",type=Path)
    parser.add_argument("fcs_folder",type=Path)
    parser.add_argument("--paired",type=Path,help="Folder with the 10.8.1 and 10.10.0 WSP variants")
    parser.add_argument("--report",type=Path,help="Write the per-gate comparison CSV")
    args = parser.parse_args()
    check(args.workspace,args.fcs_folder,args.report,args.paired)

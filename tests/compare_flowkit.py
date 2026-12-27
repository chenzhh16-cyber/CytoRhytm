"""Optional offline check on exactly two public FlowKit 8-color teaching files.

'prepare' runs in a separate reference environment. This fixture translator
intentionally supports only the pinned XML, not arbitrary Gating-ML or WSP files.
"""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import xml.etree.ElementTree as ET

import numpy as np

XML = "8_color_ICS.xml"
DIGESTS = {
    XML: "86a30d5db16c52292e1f7408211a73496720f9f3c6aefb2b734746d26dc23a21",
    "101_DEN084Y5_15_E01_008_clean.fcs": "55e2e1231e6a2b310856ef0722b59bb938277c446fe392f53dc007983ecead6d",
    "101_DEN084Y5_15_E03_009_clean.fcs": "d089c36358716d8c9ec5efc8f3c56b21e318aaff9fa0e7dc515bf3eff54009da",
}


def attributes(node):
    return {k.split("}")[-1]: v for k, v in node.attrib.items()}


def make_plan(xml):
    root = ET.parse(xml).getroot()
    scales = {}
    for item in root.findall("{*}transformation"):
        params = {k.lower(): float(v) for k, v in attributes(item[0]).items()}
        kind = "linear" if item[0].tag.endswith("flin") else "logicle"
        scales[attributes(item)["id"]] = dict(kind=kind, **params)
    spill = root.find("{*}spectrumMatrix")
    detectors = [attributes(d)["name"] for d in spill.find("{*}detectors")]
    matrix = [[float(attributes(x)["value"]) for x in row] for row in spill.findall("{*}spectrum")]
    plan = {"compensation": {"state": "uncompensated", "source": "explicit",
                             "detectors": detectors, "matrix": matrix},
            "transforms": {}, "gates": []}
    for gate in root:
        if not gate.tag.endswith("Gate"):
            continue
        meta = attributes(gate)
        rule = {"id": meta["id"], "parent": meta.get("parent_id", "All")}
        dims = gate.findall("{*}dimension")
        for key, axis in zip(("x", "y"), dims):
            detector = attributes(axis[0])["name"]
            rule[key] = detector
            plan["transforms"][detector] = scales[attributes(axis)["transformation-ref"]]
        if gate.tag.endswith("RectangleGate"):
            bounds = [float(attributes(d)[key]) for d in dims for key in ("min", "max")]
            rule.update(kind="rectangle", bounds=bounds, upper_inclusive=False)
        else:
            vertices = [[float(attributes(c)["value"]) for c in v] for v in gate.findall("{*}vertex")]
            rule.update(kind="polygon", vertices=vertices)
        plan["gates"].append(rule)
    return plan


def prepare(folder, files):
    import flowkit as fk
    xml = folder / XML
    gs = fk.parse_gating_xml(str(xml))
    plan = make_plan(xml)
    print("FlowKit", fk.__version__)
    for path in files:
        sample = fk.Sample(str(path))
        result = gs.gate_sample(sample)
        masks = {g: result.get_gate_membership(g) for g, _ in gs.get_gate_ids()}
        print(path.name, sample.event_count, {g: int(m.sum()) for g, m in masks.items()})
        with path.with_suffix(".npz").open("xb") as stream:
            np.savez_compressed(stream, **masks)
    with (folder / "plan.json").open("x") as stream:
        json.dump(plan, stream, indent=2)


def verify(output, files):
    from engine.fcs import read_sample
    from engine.analysis import prepare as process
    manifest = json.loads((output / "manifest.json").read_text())
    assert len(manifest["samples"]) == len(files)
    with (output / "events.csv").open(encoding="utf-8-sig") as stream:
        events = csv.reader(stream)
        header = next(events)
        assert header[:3] == ["sample_id", "row_index", "All"]
        for record, path in zip(manifest["samples"], files):
            sample = read_sample(path)
            assert record["sample_id"] == sample.id and record["sha256"] == DIGESTS[path.name]
            # Independent direct read of the little-endian FCS DATA bytes of these fixtures.
            with path.open("rb") as fp:
                header_bytes = fp.read(58)
                start, last = int(header_bytes[26:34]), int(header_bytes[34:42])
                fp.seek(start)
                raw = np.frombuffer(fp.read(last - start + 1), "<f4").reshape(-1, 15)
            np.testing.assert_array_equal(raw, sample.raw)
            assert record["event_count"] == len(raw)
            with np.load(path.with_suffix(".npz"), allow_pickle=False) as masks:
                assert set(header[3:]) == set(masks.files) and len(header) == 9
                expected = np.column_stack([masks[name] for name in header[3:]])
            actual = np.empty(expected.shape, dtype=np.uint8)
            for i in range(len(raw)):
                sid, row, all_flag, *flags = next(events)
                assert sid == sample.id and int(row) == i and all_flag == "1"
                actual[i] = flags
            np.testing.assert_array_equal(actual, expected)
            for j, name in enumerate(header[3:]):
                stat = record["statistics"][j+1]
                assert stat["gate_id"] == name and stat["count"] == int(expected[:, j].sum())
            # Independently check the sample's own spillover via forward mixing.
            prepared = process(sample, {"state": "uncompensated", "source": "embedded"}, {})
            comp = prepared.compensation
            indices = [sample.detectors.index(k) for k in comp["detectors"]]
            np.testing.assert_allclose(prepared.corrected[:, indices] @ comp["matrix"],
                                       sample.acquired[:, indices], rtol=1e-10, atol=1e-8)
            print(path.name, len(raw), "events verified,", expected.size, "memberships matched")
        assert next(events, None) is None


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("prepare", "verify"))
    parser.add_argument("folder", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run without -O to enable all checks")
    for filename, digest in DIGESTS.items():
        if hashlib.sha256((args.folder / filename).read_bytes()).hexdigest() != digest:
            parser.error(f"Unexpected version of {filename}")
    paths = [args.folder / name for name in DIGESTS if name.endswith(".fcs")]
    if args.action == "prepare":
        prepare(args.folder, paths)
    elif args.out:
        verify(args.out, paths)
    else:
        parser.error("--out is required for verify")

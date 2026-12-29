"""Verify the CLI walkthrough and emit a deterministic report for cross-OS comparison."""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from examples.make_samples import create


ROOT = Path(__file__).resolve().parents[1]
PLAN = ROOT / "examples" / "plan.json"
# One shared baseline for both native and portable runs. Review the three tables
# before updating this digest after an intentional change to the export format.
REFERENCE = "3461deaf796c1123440f694733add6bb309c532a0e5d9aa42a9b65e7bed19e13"
# Hand-checked zero-based rows for both detector orders, independent of engine logic.
MEMBERS = {
    "All": [0, 1, 2, 3, 4, 5],
    "Cells": [1, 2, 3, 4, 5],
    "Subset": [1, 2, 3, 4],
    "Q2": [1, 3],
}


def cli(*args):
    return subprocess.run(
        [sys.executable, "-X", "utf8", "-m", "engine", *args], cwd=ROOT,
        check=True, stdout=subprocess.PIPE, encoding="utf-8",
    ).stdout


def read_csv(path):
    with path.open(encoding="utf-8-sig", newline="") as stream:
        return list(csv.DictReader(stream))


def check(label, actual, expected):
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def verify(folder):
    inputs, results = folder / "sample files", folder / "results"
    create(inputs)
    files = [inputs / "a.fcs", inputs / "b.fcs"]
    hashes = [sha256(path.read_bytes()).hexdigest() for path in files]
    ids = ["s_" + digest[:20] for digest in hashes]

    inspected = json.loads(cli("inspect", *files))
    cli("analyze", *files, "--plan", PLAN, "--out", results)
    manifest = json.loads((results / "manifest.json").read_text(encoding="utf-8"))
    for label, data in (("inspect", inspected), ("analyze", manifest)):
        samples = data["samples"]
        check(label + " fingerprints", [s["sha256"] for s in samples], hashes)
        check(label + " sample IDs", [s["sample_id"] for s in samples], ids)
        check(label + " events", [s["event_count"] for s in samples], [6, 6])
        check(label + " panel alignment", [s["panel_to_source"] for s in samples],
              [[1, 2, 3, 4, 5], [5, 3, 4, 1, 2]])
    check("compensation", [s["compensation"]["applied"] for s in manifest["samples"]], [True, True])

    events = read_csv(results / "events.csv")
    expected = [
        {"sample_id": sid, "row_index": str(i),
         **{gate: str(int(i in rows)) for gate, rows in MEMBERS.items()}}
        for sid in ids for i in MEMBERS["All"]
    ]
    check("event keys and gate membership", events, expected)
    stats = read_csv(results / "statistics.csv")
    check("counts", [(r["sample_id"], r["gate_id"], int(r["count"])) for r in stats],
          [(sid, gate, len(rows)) for sid in ids for gate, rows in MEMBERS.items()])
    return {"events": events, "statistics": stats, "channels": read_csv(results / "channels.csv")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="JSON report file")
    output = parser.parse_args().out
    with TemporaryDirectory() as tmp:
        report = verify(Path(tmp))
    output.parent.mkdir(parents=True, exist_ok=True)
    # Avoid CRLF translation on Windows. No temporary paths or host metadata.
    payload = (json.dumps(report, sort_keys=True, indent=2) + "\n").encode("utf-8")
    output.write_bytes(payload)
    digest = sha256(payload).hexdigest()
    print("CLI report SHA-256", digest)
    if digest != REFERENCE:
        print(payload.decode("utf-8"))
        raise SystemExit(f"CLI output differs from the shared reference {REFERENCE}")


if __name__ == "__main__":
    main()

"""Exercise all analysis routes in the same worker, including a failed request."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import numpy as np

from examples.make_workbench import create


class AnalysisProtocolTest(unittest.TestCase):
    def test_same_worker(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sizes = [500, 600]
            project = json.loads(create(root / "demo", sizes, with_time=True).read_text())
            engine = os.getenv("CYTO_ANALYSIS_WORKER")
            binary = [engine] if engine else [sys.executable, "-m", "engine.desktop"]
            requests = []

            def request(name, **kwargs):
                requests.append(dict(protocol=2, serial=len(requests), project=project, command=name, **kwargs))

            request("groupComparison", toolInput=dict(groups=[[1, 3, 5], [4, 5, 9]], paired=False, rank=False))
            request("assay", toolInput=dict(kind="boolean", method="patterns", parent="All",
                                            indices=[0, 1], gates=["Region A"]))
            request("quality", toolInput=dict(mode="acquisition", channel="Blue-A", bins=10))
            request("proliferation", toolInput=dict(indices=[0], parent="All", channel="Blue-A"))
            tubes = []
            with (root / "tool-labels.bin").open("wb") as out:
                for i, size in enumerate(sizes):
                    rows = np.arange(size, dtype="<u4")
                    np.column_stack((np.full_like(rows, i), rows, rows % 2)).tofile(out)
                    tubes.append(dict(index=i, sizes=[size // 2] * 2, arm=i+1, replicate=str(i),
                                      sha=project["fingerprints"][i]))
            request("differential", toolInput=dict(parent="All", markers=["Blue-A"], k=2, tubes=tubes,
                                                   minimum=5, confirmed=True, adjusted=False))
            request("quality", toolInput={})
            request("summaries")
            run = subprocess.run(binary+[directory], input="".join(json.dumps(r)+"\n" for r in requests),
                                 capture_output=True, text=True, check=True, timeout=90)
            replies = [json.loads(line) for line in run.stdout.splitlines()]
            self.assertEqual([r["serial"] for r in replies], list(range(len(requests))))
            for i, response in enumerate(replies):
                self.assertEqual("error" in response, i == 5, str(response)[:240])
            self.assertEqual(replies[0]["tests"][0]["method"], "welchT")
            rows = replies[1]["result"]["rows"]
            for index, n in enumerate(sizes):
                self.assertEqual(sum(r["values"]["count"] for r in rows if r["index"] == index), n)
            self.assertEqual(len(replies[2]["result"]["tubes"]), 2)
            self.assertEqual(len(replies[3]["result"]["rows"]), 1)
            diff = replies[4]["result"]
            self.assertEqual(diff["rows"][0]["values"], [50., 50.])
            self.assertEqual(diff["tested"], 0)  # One replicate per group
            self.assertEqual(len(replies[6]["samples"]), 2)

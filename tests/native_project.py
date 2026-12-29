"""Read analysis arrays from the native UI test build or a legacy fixture."""
import base64
import hashlib
import json
import re


def load(path):
    def resolve(item):
        if set(item) != {"sha256", "bytes"}:
            return item
        digest = item["sha256"]
        if not re.fullmatch("[0-9a-f]{64}", digest):
            raise ValueError("Invalid result file name")
        raw = (path.parent / ".test-local-results" / (digest + ".bin")).read_bytes()
        if len(raw) != item["bytes"] or hashlib.sha256(raw).hexdigest() != digest:
            raise ValueError("Damaged native test result")
        return base64.b64encode(raw)

    doc = json.loads(path.read_text(), object_hook=resolve)
    return doc["project"] if doc["schema"] == 8 else doc

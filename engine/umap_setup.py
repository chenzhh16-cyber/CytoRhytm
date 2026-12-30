"""First-use commands for the frozen worker. Never open a project or user FCS."""
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import sys


@lru_cache(maxsize=1)
def cache_root():
    from llvmlite import binding as llvm

    version = (Path(sys._MEIPASS) / "engine-version.txt").read_text().strip()
    if len(version) != 64 or not version.isalnum():
        raise RuntimeError("Invalid analysis engine version")
    target = [llvm.get_process_triple(), llvm.get_host_cpu_name(),
              sorted(llvm.get_host_cpu_features().items())]
    cpu = hashlib.sha256(json.dumps(target).encode()).hexdigest()[:24]
    return Path.home() / "Library/Application Support/CytoRhytm/UMAP" / version / cpu


def snapshot(root):
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.glob("*/*")) if p.suffix in {".nbi", ".nbc"} and p.is_file()}


def ready(root):
    try:
        expected = json.loads((root / "ready.json").read_text())
        if not isinstance(expected, dict) or not expected:
            return False
        # Additional modules may appear after preparation. The original indexes
        # and their compiled functions must still be intact.
        files = snapshot(root)
        return all(files.get(path) == digest for path, digest in expected.items())
    except (OSError, ValueError):
        return False


def compile_examples(completed):
    import numpy as np
    from .reduction import embed

    rng = np.random.default_rng(42)
    # Small exact, approximate, and high-dimensional hybrid forest paths.
    for step, (n, features) in enumerate(((256, 3), (4200, 3), (50000, 44)), start=2):
        x = rng.standard_normal((n, features), dtype=np.float32)
        x.setflags(write=False)
        embed(x, neighbors=15, epochs=30, min_dist=.1, seed=42,
              progress=(lambda _: completed(1)) if step == 2 else None)
        completed(step)


def prepare(root, completed):
    import fcntl

    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (root / "compile.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if ready(root):
            return
        marker = root / "ready.json"
        if marker.exists():
            # Discard just this engine/CPU's damaged cache. A cancelled first
            # attempt has no marker and can keep its atomic Numba outputs.
            for item in root.glob("*/*"):
                if item.suffix in {".nbi", ".nbc"} and not item.parent.is_symlink():
                    item.unlink(missing_ok=True)
            marker.unlink(missing_ok=True)
        compile_examples(completed)
        files = snapshot(root)
        for package in ("umap", "pynndescent"):
            if not any(p.startswith(package + "/") and p.endswith(".nbc") for p in files):
                raise RuntimeError(f"No compiled functions saved for {package}")
        tmp = root / "ready.tmp"
        tmp.write_text(json.dumps(files, sort_keys=True))
        tmp.replace(marker)


def main(command):
    root = cache_root()
    if command == "--prepare-umap":
        from contextlib import redirect_stdout
        with redirect_stdout(sys.stderr):
            prepare(root, lambda step: os.write(1, bytes([step])))
    return 0 if ready(root) else 3

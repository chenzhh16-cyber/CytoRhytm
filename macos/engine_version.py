"""Content version of the frozen engine, independent of the outer app/signature."""
import hashlib
from importlib import metadata
from pathlib import Path
import sys


def engine_version(root, packages=None):
    digest = hashlib.sha256()

    def add(name, data):
        digest.update(name.encode() + b"\0" + hashlib.sha256(data).digest())

    add("python", sys.version.split()[0].encode())
    files = [p for p in (root / "engine").rglob("*") if p.suffix in {".py", ".c", ".h"}]
    files.extend(root / path for path in (
        "macos/worker.py", "macos/engine_version.py", "macos/build-worker.sh",
        "macos/build-som.sh", "macos/build-polygon.sh", "macos/requirements-mlx.txt",
        "requirements-engine.txt", "requirements-umap.txt"))
    for path in sorted(files):
        add(path.relative_to(root).as_posix(), path.read_bytes())
    # Include dependency builds, not the build machine's absolute paths or timestamps.
    if packages is None:
        packages = metadata.distributions()
    for package in sorted(packages, key=lambda p: p.name.lower()):
        add(package.name, package.version.encode())
        for f in sorted(package.files or (), key=str):
            if f.hash and ".." not in f.parts and f.suffix in {".py", ".so", ".dylib", ".metallib"}:
                add(str(f), f.hash.value.encode())
    return digest.hexdigest()


if __name__ == "__main__":
    print(engine_version(Path(__file__).resolve().parents[1]))

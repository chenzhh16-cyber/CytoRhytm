"""Check the actual arm64 slices, including cached PyInstaller files."""
from hashlib import sha256
from pathlib import Path
import plistlib
import re
import subprocess
import sys


def check(app):
    root = app / "Contents"
    info = plistlib.loads((root / "Info.plist").read_bytes())
    if info.get("LSMinimumSystemVersion") != "14.0":
        raise SystemExit("Expected LSMinimumSystemVersion 14.0")
    if "SUFeedURL" in info or (root / "Frameworks/Sparkle.framework").exists():
        raise SystemExit("Unexpected in-app updater in GitHub build")
    check_binaries(root, root / "Resources/CytoEngine", [root / "MacOS/CytoRhytm"])


def check_binaries(root, worker, required):
    internal = worker / "_internal"
    version = internal / "engine-version.txt"
    if not version.is_file() or not re.fullmatch(r"[0-9a-f]{64}", version.read_text().strip()):
        raise SystemExit("Missing engine version. Run bash macos/build-worker.sh first.")
    for package in ("umap_learn-0.6.1", "pynndescent-0.8.2", "numba-0.68.1",
                    "llvmlite-0.50.0", "scikit_learn-1.9.1"):
        if not (internal / f"{package}.dist-info/METADATA").is_file():
            raise SystemExit(f"Missing UMAP dependency metadata: {package}")
    mlx = internal / "mlx"
    shaders = mlx / "lib/mlx.metallib"
    # Metal shader libraries do not have Mach-O deployment targets. Check the
    # exact shader payload from the pinned macOS 14 mlx-metal wheel instead.
    digest = sha256()
    with shaders.open("rb") as src:
        for chunk in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != "ec8ff5107227f9f683f1d61c7940dbfc2a90fb199bf41dce11beb0db5393fca0":
        raise SystemExit("Unexpected Metal shaders. Rebuild with macos/requirements-mlx.txt")

    binaries = []
    for path in root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as src:
            if src.read(4).hex() in {"cffaedfe", "cefaedfe", "cafebabe", "cafebabf"}:
                binaries.append(path)
    for path in (*required, worker / "CytoEngine",
                 mlx / "core.cpython-311-darwin.so", mlx / "lib/libmlx.dylib",
                 internal / "engine/som.dylib", internal / "engine/polygon.dylib",
                 internal / "llvmlite/binding/libllvmlite.dylib",
                 internal / "numba/_dispatcher.cpython-311-darwin.so",
                 internal / "numba/np/ufunc/workqueue.cpython-311-darwin.so",
                 internal / "sklearn/utils/_openmp_helpers.cpython-311-darwin.so"):
        if path not in binaries:
            raise SystemExit(f"Missing native component: {path}")
    output = subprocess.check_output(["otool", "-arch", "arm64", "-l", *binaries], text=True)
    checked = set()
    for line in output.splitlines():
        if line.endswith(":") and not line.startswith(" "):
            current = Path(line[:-1].split(" (architecture ")[0])
        match = re.fullmatch(r"\s*minos ([\d.]+)", line)
        if match:
            version = match[1]
            if tuple(map(int, version.split("."))) > (14, 0, 0):
                raise SystemExit(f"{current} requires macOS {version}, expected 14.0 or earlier")
            checked.add(current)
    missing = set(binaries) - checked
    if missing:
        raise SystemExit(f"Cannot verify arm64 deployment targets: {missing}")
    print(f"macOS 14.0: verified {len(checked)} arm64 binaries and MLX Metal shaders")


if __name__ == "__main__":
    if sys.argv[1] == "--worker":
        worker = Path(sys.argv[2]).resolve()
        check_binaries(worker, worker, [])
    else:
        check(Path(sys.argv[1]).resolve())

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
    worker = root / "Resources/CytoEngine"
    mlx = worker / "_internal/mlx"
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
    for path in (root / "MacOS/CytoRhytm", worker / "CytoEngine",
                 mlx / "core.cpython-311-darwin.so", mlx / "lib/libmlx.dylib",
                 worker / "_internal/engine/som.dylib", worker / "_internal/engine/polygon.dylib"):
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
    check(Path(sys.argv[1]).resolve())

#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export PYINSTALLER_CONFIG_DIR="$PWD/.cytorhytm/pyinstaller-cache"
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-worker.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
# pip can keep a newer-OS wheel if the package version is unchanged.
.cytorhytm/bundle-env/bin/python - <<'PY'
from importlib.metadata import distribution, version
from pathlib import Path
for line in Path("requirements-engine.txt").read_text().splitlines():
    if "==" in line:
        name, expected = line.split("==")
        if version(name) != expected:
            raise SystemExit(f"Expected {name}=={expected}, found {version(name)}")
for name in ("mlx", "mlx-metal"):
    package = distribution(name)
    if not any(line.endswith("-macosx_14_0_arm64") for line in package.read_text("WHEEL").splitlines()):
        raise SystemExit(f"Wrong {name} platform. Run .cytorhytm/bundle-env/bin/python -m pip install "
                         "--force-reinstall --no-deps -r macos/requirements-mlx.txt")
PY
.cytorhytm/bundle-env/bin/python macos/engine_version.py > "$stage/engine-version.txt"
echo "CytoEngine $(cut -c1-12 "$stage/engine-version.txt")"
# Discover modules from the pinned wheel without importing mlx.nn/optimizers.
# Importing them initializes Metal and can abort PyInstaller on headless hosts.
.cytorhytm/bundle-env/bin/python - <<'PYMLX' > "$stage/mlx-modules"
from importlib.metadata import distribution
for path in distribution("mlx").files:
    if path.parts[0] == "mlx" and path.suffix == ".py":
        print(".".join(path.with_suffix("").parts).removesuffix(".__init__"))
PYMLX
mlx_imports=(--hidden-import mlx.core)
while read -r module; do mlx_imports+=(--hidden-import "$module"); done < "$stage/mlx-modules"
bash macos/build-som.sh "$stage"
bash macos/build-polygon.sh "$stage"
.cytorhytm/bundle-env/bin/python -m PyInstaller --noconfirm --onedir --name CytoEngine \
  --distpath "$stage" --workpath "$stage/work" \
  --specpath .cytorhytm --paths "$PWD" --copy-metadata FlowIO --copy-metadata FlowUtils \
  --add-data "$stage/engine-version.txt:." --hidden-import engine.umap_locator \
  --add-binary "$stage/som.dylib:engine" \
  --add-binary "$stage/polygon.dylib:engine" \
  --collect-binaries mlx --add-data "$PWD/.cytorhytm/bundle-env/lib/python3.11/site-packages/mlx/lib/mlx.metallib:mlx/lib" \
  --exclude-module mlx_vis --exclude-module matplotlib --exclude-module umap.parametric_umap \
  "${mlx_imports[@]}" \
  --copy-metadata mlx --copy-metadata mlx-metal \
  --copy-metadata umap-learn --copy-metadata pynndescent --copy-metadata numba \
  --copy-metadata llvmlite --copy-metadata scikit-learn --hidden-import numba.np.ufunc.workqueue \
  --copy-metadata joblib --copy-metadata threadpoolctl --copy-metadata cloudpickle --copy-metadata narwhals \
  --copy-metadata scipy \
  --copy-metadata numpy --noupx --log-level WARN "$PWD/macos/worker.py"
# Keep intermediate files together in synced Documents folders.
COPYFILE_DISABLE=1 tar -cf "$stage/worker.tar" -C "$stage" CytoEngine
mv -f "$stage/worker.tar" .cytorhytm/worker.tar

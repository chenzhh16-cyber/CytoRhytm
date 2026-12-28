#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export PYINSTALLER_CONFIG_DIR="$PWD/.cytorhytm/pyinstaller-cache"
stage=$(mktemp -d "${TMPDIR:-/tmp}/cytorhytm-worker.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
bash macos/build-som.sh "$stage"
bash macos/build-polygon.sh "$stage"
.cytorhytm/bundle-env/bin/python -m PyInstaller --noconfirm --onedir --name CytoEngine \
  --distpath "$stage" --workpath "$stage/work" \
  --specpath .cytorhytm --paths "$PWD" --copy-metadata FlowIO --copy-metadata FlowUtils \
  --add-binary "$stage/som.dylib:engine" \
  --add-binary "$stage/polygon.dylib:engine" \
  --collect-binaries mlx --add-data "$PWD/.cytorhytm/bundle-env/lib/python3.11/site-packages/mlx/lib/mlx.metallib:mlx/lib" \
  --collect-data mlx_vis --exclude-module matplotlib \
  --collect-submodules mlx \
  --copy-metadata mlx --copy-metadata mlx-metal --copy-metadata mlx-vis \
  --copy-metadata scipy \
  --copy-metadata numpy --noupx --log-level WARN "$PWD/macos/worker.py"
# Keep intermediate files together in synced Documents folders.
COPYFILE_DISABLE=1 tar -cf "$stage/worker.tar" -C "$stage" CytoEngine
mv -f "$stage/worker.tar" .cytorhytm/worker.tar

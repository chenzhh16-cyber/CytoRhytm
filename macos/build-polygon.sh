#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
dest="${1:-.cytorhytm/native}"
mkdir -p "$dest"
clang -O3 -std=c11 -fno-fast-math -ffp-contract=off -dynamiclib -mmacosx-version-min=14.0 \
  -install_name @rpath/polygon.dylib engine/polygon.c -o "$dest/polygon.dylib"

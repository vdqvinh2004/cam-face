#!/bin/sh
# Makes sure model/facelivtv2-s-fp32.mlmodelc is present and matches its pinned hashes. A clone has no model:
# it is downloaded from the model-1 release asset (CC BY-SA 4.0, see MODEL.md). The same hashes are in
# source/ModelStore.swift.
set -eu
here=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
name=facelivtv2-s-fp32.mlmodelc
model="$here/$name"

verify() {
    (cd "$1" && /usr/bin/shasum -a 256 -c - <<'SUMS') >/dev/null
34ce571f55acb52339e643590de95febf6a1c2dacaad5d3d914ffff5ae74a28a  model.mil
fd6f920585c97d9465e4926f08e54fc764a0616e3350b61ab87ec4c418a34c9e  coremldata.bin
1af697c914162e68e907b6bbf40e80ed5c15cfafe7d92decf63acc6fc17060eb  weights/weight.bin
c49efc5f6608106aadd8ec7bc8c73904091cfbeef6e2cee197bdc0396ddb3223  analytics/coremldata.bin
SUMS
}

if [ ! -d "$model" ]; then
    work=$(mktemp -d "${TMPDIR:-/tmp}/camface-model.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    echo "Downloading the face model (model-1 release asset)" >&2
    /usr/bin/curl -fsSL --proto '=https' -o "$work/model.zip" \
        "https://github.com/vdqvinh2004/cam-face/releases/download/model-1/$name.zip"
    /usr/bin/ditto -x -k "$work/model.zip" "$work/unpacked"
    verify "$work/unpacked/$name" || { echo "Downloaded model does not match its pinned hashes" >&2; exit 1; }
    mv "$work/unpacked/$name" "$model"
fi
verify "$model" || { echo "$model does not match its pinned hashes" >&2; exit 1; }

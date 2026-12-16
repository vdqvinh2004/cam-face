#!/bin/sh
# Invented-input checks and the cam-face self-test only. No camera, Keychain or unlock. Not a release check.
set -eu
cd "$(dirname "$0")/../.."

failed=0
python3 -B specs/003-cam-face/check_delivery_model.py || failed=1
python3 -B specs/003-cam-face/check_presentations.py --self-test || failed=1

scratch=$(mktemp -d "${TMPDIR:-/tmp}/camface-offline.XXXXXXXX")
trap 'rm -f "$scratch/witness"; rmdir "$scratch"' EXIT
witness=specs/003-cam-face/witness
for mode in -Onone -O; do
    printf 'Witness %s: ' "$mode"
    if ! /usr/bin/xcrun --sdk macosx swiftc "$mode" -swift-version 6 \
        -strict-concurrency=complete -warnings-as-errors -target arm64-apple-macos15.0 \
        "$witness/LoginWindowWitness.swift" "$witness/LoginWindowWitnessChecks.swift" \
        -o "$scratch/witness" || ! "$scratch/witness"; then
        failed=1
    fi
done

# The shipped app's logic and model fixture (unsigned, unbundled: no camera, Keychain or vault access).
app=apps/CamFace
printf 'cam-face self-test: '
if ! sh "$app/model/fetch.sh" \
    || ! /usr/bin/xcrun swift build -c release --package-path "$app" >/dev/null \
    || ! "$(/usr/bin/xcrun swift build -c release --package-path "$app" --show-bin-path)/CamFace" \
        --self-test "$app/model/facelivtv2-s-fp32.mlmodelc" "$app/model/fixtures"; then
    failed=1
fi

if [ "$failed" -ne 0 ]; then
    printf '%s\n' 'OFFLINE CHECKS FAILED (not a release check)' >&2
    exit 1
fi
printf '%s\n' 'OFFLINE CHECKS PASSED (not a release check)'

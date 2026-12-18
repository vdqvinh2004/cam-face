#!/bin/sh
# Builds the release assets into apps/CamFace/dist/:
#   CamFace-<version>-macos-arm64.zip (+ .sha256)  the app, without the model; CamKit's updater reads these
#   CamFace-<version>-macos-arm64.dmg (+ .sha256)  the same app as a drag-to-install disk image, the first download
#                                                  (CamKit's make-dmg.sh, needs uv)
#   facelivtv2-s-fp32.mlmodelc.zip (+ .sha256)     the model-1 asset: the model folder plus MODEL.md
# Needs the project signing certificate: in-app updates accept only an app signed with that same leaf.
set -eu
here=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
version=$(sed -n 's/^version=\([^ ]*\).*/\1/p' "$here/build.sh")
cert=F13E5527F7F83774C9AB9F60534DBEF7F2A2892B
dist="$here/dist"
name="CamFace-$version-macos-arm64"
model=facelivtv2-s-fp32.mlmodelc

/usr/bin/security find-identity -v -p codesigning | grep -q "$cert" || { echo "signing certificate $cert not found" >&2; exit 1; }
# A published version is never rebuilt: its zip and checksum would change under the same name.
[ ! -e "$dist/$name.zip" ] || { echo "$dist/$name.zip exists; bump version= in build.sh" >&2; exit 1; }
# A release must come from a commit, like CamLid's and CamNotch's (ALLOW_DIRTY=1 to override).
[ -z "$(git -C "$here" status --porcelain)" ] || [ "${ALLOW_DIRTY:-0}" = 1 ] || { echo "uncommitted changes; release from a commit" >&2; exit 1; }

CAMFACE_SIGN_IDENTITY=$cert CAMFACE_BUNDLE_MODEL=0 sh "$here/build.sh"
app="$here/build/CamFace.app"
[ ! -e "$app/Contents/Resources/$model" ] || { echo "release app must not carry the model" >&2; exit 1; }

mkdir -p "$dist"
/usr/bin/ditto -c -k --keepParent "$app" "$dist/$name.zip"
check="$here/build/unzipped"
/usr/bin/ditto -x -k "$dist/$name.zip" "$check"
/usr/bin/codesign --verify --deep --strict "$check/CamFace.app"   # the signature must survive the archive; --deep as the updater checks
camkit="$here/Packages/cam-kit"   # present while `swift package edit cam-kit` points at a local checkout
[ -d "$camkit" ] || camkit="$here/.build/checkouts/cam-kit"
rm -f "$dist/$name.dmg"
sh "$camkit/scripts/make-dmg.sh" "$app" "$dist/$name.dmg" >/dev/null

stage="$here/build/model-asset"
mkdir -p "$stage"
/usr/bin/ditto "$here/model/$model" "$stage/$model"
cp "$here/model/MODEL.md" "$stage/"
rm -f "$dist/$model.zip"
/usr/bin/ditto -c -k "$stage" "$dist/$model.zip"

(cd "$dist" && /usr/bin/shasum -a 256 "$name.zip" > "$name.zip.sha256" \
    && /usr/bin/shasum -a 256 "$name.dmg" > "$name.dmg.sha256" \
    && /usr/bin/shasum -a 256 "$model.zip" > "$model.zip.sha256" && cat ./*.sha256)
printf 'RELEASE_OK %s\n' "$dist"

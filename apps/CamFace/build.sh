#!/bin/sh
# Build CamFace (final user-space app) into apps/CamFace/build/CamFace.app; `--install` also copies it
# to ~/Applications. Signs with a stable identity so camera/Accessibility grants and Keychain access
# survive rebuilds (an ad-hoc signature changes with every build).
set -eu
umask 077
version=1.7.3   # CFBundleShortVersionString; release tags are v<version>
build_number=17
here=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
build="$here/build"
rm -rf "$build"; mkdir -p "$build"

# FaceLiVTv2-S FP32 Core ML (provenance and license: model/MODEL.md). fetch.sh downloads it if missing and checks
# its pinned hashes. CAMFACE_BUNDLE_MODEL=0 leaves it out of the app (releases: the app downloads it instead).
model_src="$here/model/facelivtv2-s-fp32.mlmodelc"
fixtures="$here/model/fixtures"
sh "$here/model/fetch.sh"

# SwiftPM (Package.swift): the app target plus CamKit, the shared Cam Group package.
# SwiftPM stamps the binary with the deployment target as its SDK version (15.0). macOS then draws SwiftUI in the
# old style for compatibility (outlined Form sections, other contrast), unlike CamLid built by Xcode. Stamp the real
# SDK, as Xcode does.
sdk_flags="-Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker $(xcrun --show-sdk-version)"
xcrun swift build -c release --package-path "$here" $sdk_flags >/dev/null
products=$(xcrun swift build -c release --package-path "$here" $sdk_flags --show-bin-path)
cp "$products/CamFace" "$build/CamFace"
"$products/CamFace" --self-test "$model_src" "$fixtures"

identity=${CAMFACE_SIGN_IDENTITY:-}
if [ -z "$identity" ] && /usr/bin/security find-identity -v -p codesigning | grep -q F13E5527F7F83774C9AB9F60534DBEF7F2A2892B; then
    identity=F13E5527F7F83774C9AB9F60534DBEF7F2A2892B
fi
if [ -z "$identity" ]; then
    echo "WARNING: no stable signing identity; ad-hoc signing means permissions and Keychain access reset on every rebuild" >&2
    identity=-
fi

# Keychain helper: rebuilt only when vault/Vault.swift changes. Its unchanged binary keeps the owner's
# "Always Allow", because a certificate without a Team ID makes the keychain trust each cdhash.
vault="$here/vault/CamFaceVault"
vault_sum=$(/usr/bin/shasum -a 256 "$here/vault/Vault.swift" | cut -d' ' -f1)
if [ ! -x "$vault" ] || [ "$(cat "$here/vault/source.sha256" 2>/dev/null)" != "$vault_sum" ]; then
    xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O -target arm64-apple-macos15.0 \
        "$here/vault/Vault.swift" -framework Security -framework LocalAuthentication -o "$vault"
    /usr/bin/codesign --force --sign "$identity" --identifier local.camface.vault --options runtime --timestamp=none "$vault"
    echo "$vault_sum" > "$here/vault/source.sha256"
    echo "NOTE: CamFaceVault rebuilt; the keychain will ask once more for each item" >&2
fi
# A caller that is not CamFace (here: this shell) must be refused.
if "$vault" exists login-password 2>"$build/vault.err" || ! grep -q caller_untrusted "$build/vault.err"; then
    echo "CamFaceVault did not refuse an untrusted caller" >&2; exit 1
fi

app="$build/CamFace.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Keep the unstripped executable for diagnostics; sign only after stripping the shipping copy.
xcrun strip -S -x -o "$app/Contents/MacOS/CamFace" "$build/CamFace"
# Localized strings (en, vi) for CamFace and CamKit; Bundle.module finds them in Contents/Resources.
for bundle in CamFace_CamFace.bundle CamKit_CamKit.bundle; do
    /usr/bin/ditto "$products/$bundle" "$app/Contents/Resources/$bundle"
done
mkdir -p "$app/Contents/Resources/vi.lproj"
printf '"NSCameraUsageDescription" = "CamFace dùng camera để đăng ký khuôn mặt và nhận diện bạn khi Mac đang khóa. Ảnh không được lưu.";\n' \
    > "$app/Contents/Resources/vi.lproj/InfoPlist.strings"
if [ "${CAMFACE_BUNDLE_MODEL:-1}" != 0 ]; then
    /usr/bin/ditto "$model_src" "$app/Contents/Resources/facelivtv2-s-fp32.mlmodelc"
fi
# Dock icon: Liquid Glass Assets.car plus an AppIcon.icns fallback, from icon/AppIcon.icon.
xcrun actool "$here/icon/AppIcon.icon" --compile "$app/Contents/Resources" --platform macosx --optimization space \
    --minimum-deployment-target 15.0 --app-icon AppIcon --output-partial-info-plist "$build/icon.plist" >/dev/null
mkdir -p "$app/Contents/Helpers"
/usr/bin/ditto "$vault" "$app/Contents/Helpers/CamFaceVault"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.camface.app</string>
    <key>CFBundleName</key><string>CamFace</string>
    <key>CFBundleDisplayName</key><string>CamFace</string>
    <key>CFBundleExecutable</key><string>CamFace</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>$build_number</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>vi</string></array>
    <key>NSHumanReadableCopyright</key><string>© 2026 Cam Group. Face model FaceLiVTv2-S: CC BY-SA 4.0.</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSMultipleInstancesProhibited</key><true/>
    <key>LSUIElement</key><true/>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>CamFace uses the camera to enroll your face and recognize you while the Mac is locked. No images are stored.</string>
</dict>
</plist>
PLIST
cat > "$build/app.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.camera</key><true/></dict></plist>
PLIST

/usr/bin/xattr -cr "$app"
/usr/bin/codesign --force --sign "$identity" --options runtime --timestamp=none --entitlements "$build/app.entitlements" "$app"
/usr/bin/codesign --verify --strict "$app"
# The Cam Group rules the compiler cannot see (menu bar app, x.y.z version, CamKit resources, current SDK stamp).
camkit="$here/Packages/cam-kit"   # present while `swift package edit cam-kit` points at a local checkout
[ -d "$camkit" ] || camkit="$here/.build/checkouts/cam-kit"
sh "$camkit/scripts/check-source.sh" "$here/source" >/dev/null
sh "$camkit/scripts/check-app.sh" "$app" >/dev/null
(cd "$build" && /usr/bin/shasum -a 256 CamFace.app/Contents/MacOS/CamFace CamFace.app/Contents/Helpers/CamFaceVault > SHA256SUMS)

if [ "${1:-}" = "--install" ]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/CamFace.app"
    /usr/bin/ditto "$app" "$HOME/Applications/CamFace.app"
    printf 'INSTALLED %s\n' "$HOME/Applications/CamFace.app"
fi
printf 'BUILD_OK %s\n' "$app"

#!/bin/bash
# Builds, signs, verifies and packages Lumoff into dist/.
#
#   SIGN_IDENTITY  required. "-" signs ad hoc; anything else is passed to
#                  codesign with the hardened runtime and a secure timestamp.
#   NOTARY_PROFILE optional. Keychain profile name for notarytool. When set,
#                  the zip is submitted, the app is stapled and the zip rebuilt.
#
# No password is read or printed; notarytool uses the keychain profile only.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    echo "error: SIGN_IDENTITY is required (use SIGN_IDENTITY=- for ad hoc)" >&2
    exit 1
fi

step() {
    printf '==> %s\n' "$1"
}

PROJECT="Lumoff.xcodeproj"
SCHEME="Lumoff"
DERIVED="$ROOT/build/release"

step "Reading version"
VERSION="$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>/dev/null \
    | awk -F ' = ' '/ MARKETING_VERSION = / { print $2; exit }')"
if [[ -z "$VERSION" ]]; then
    echo "error: could not read MARKETING_VERSION" >&2
    exit 1
fi
echo "Lumoff $VERSION"

step "Building Release"
# Debug symbols are stripped because they contain the build machine's paths.
rm -rf "$DERIVED"
xcodebuild \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DERIVED" \
    -jobs "${BUILD_JOBS:-2}" \
    COMPILER_INDEX_STORE_ENABLE=NO \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ENABLE_HARDENED_RUNTIME=YES \
    DEPLOYMENT_POSTPROCESSING=YES \
    STRIP_INSTALLED_PRODUCT=YES \
    STRIP_STYLE=debugging \
    build >/dev/null

APP="$DERIVED/Build/Products/Release/Lumoff.app"
if [[ ! -d "$APP" ]]; then
    echo "error: build did not produce $APP" >&2
    exit 1
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "Ad-hoc signature requested: skipping Developer ID re-sign and notarization."
else
    step "Signing with hardened runtime and secure timestamp"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi

step "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
ENTITLEMENTS="$(codesign -d --entitlements - "$APP" 2>/dev/null || true)"
if printf '%s' "$ENTITLEMENTS" | grep -q 'get-task-allow'; then
    echo "error: get-task-allow entitlement is present in the signed app" >&2
    exit 1
fi
if ! lipo -archs "$APP/Contents/MacOS/Lumoff" | grep -qw arm64; then
    echo "error: app binary is not arm64" >&2
    exit 1
fi

step "Packaging"
mkdir -p dist
DIST_APP="$ROOT/dist/Lumoff.app"
ZIP="$ROOT/dist/Lumoff-${VERSION}.zip"
rm -rf "$DIST_APP" "$ZIP"
ditto "$APP" "$DIST_APP"
ditto -c -k --keepParent "$DIST_APP" "$ZIP"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        echo "error: notarization needs a Developer ID identity, not an ad-hoc signature" >&2
        exit 1
    fi
    step "Submitting $ZIP to notarytool (keychain profile: $NOTARY_PROFILE)"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    step "Stapling"
    xcrun stapler staple "$DIST_APP"
    xcrun stapler validate "$DIST_APP"
    codesign --verify --deep --strict --verbose=2 "$DIST_APP"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$DIST_APP" "$ZIP"
    echo "Notarized and stapled: $ZIP"
else
    echo "NOTARY_PROFILE is not set: $ZIP is signed but NOT notarized."
fi

echo "App: $DIST_APP"
echo "Zip: $ZIP"

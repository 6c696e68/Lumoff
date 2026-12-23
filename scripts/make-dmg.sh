#!/bin/bash
# Packages Lumoff.app into a disk image with a drag-to-Applications window.
#
#   scripts/make-dmg.sh <Lumoff.app> <output.dmg>
#
# Uses dmgbuild, installed into build/dmg-venv on the first run. The disk image
# is not signed here; see scripts/release.sh.

set -euo pipefail

DMGBUILD_VERSION="2.0.0"

if [[ $# -ne 2 || ! -d "$1" ]]; then
    echo "usage: $0 <Lumoff.app> <output.dmg>" >&2
    exit 1
fi

APP="$1"
DMG="$2"
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV="$SCRIPTS/../build/dmg-venv"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if ! "$VENV/bin/python3" -c "from importlib.metadata import version; assert version('dmgbuild') == '$DMGBUILD_VERSION'" 2>/dev/null; then
    rm -rf "$VENV"
    python3 -m venv "$VENV"
    "$VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
fi

swift "$SCRIPTS/make-dmg-background.swift" "$WORK"
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/background.tiff" >/dev/null 2>&1

rm -f "$DMG"
"$VENV/bin/dmgbuild" -s "$SCRIPTS/dmg-settings.py" \
    -D app="$APP" -D background="$WORK/background.tiff" \
    "Lumoff" "$DMG" >/dev/null
hdiutil verify -quiet "$DMG"

#!/bin/bash
# Script to extract Unity Licensing Client from the latest Unity Hub .deb package.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/extract-common.sh
source "$SCRIPT_DIR/lib/extract-common.sh"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

CATALOG="$WORKDIR/catalog.tsv"
fetch_hub_catalog "$CATALOG"

LATEST_ROW=$(tail -n 1 "$CATALOG")
HUB_VERSION=$(printf '%s' "$LATEST_ROW" | cut -f1)
DEB_PATH=$(printf '%s' "$LATEST_ROW" | cut -f2)

if [ -z "$DEB_PATH" ]; then
    echo "Could not find unityhub .deb in Packages file." >&2
    exit 1
fi

echo "Extracting Linux Unity Licensing Client from Unity Hub $HUB_VERSION ($(basename "$DEB_PATH"))"
VERSION=$(extract_linux_deb "$DEB_REPO_URL/$DEB_PATH" "$WORKDIR" "$PWD")

printf '%s' "$VERSION" > ulc_version_linux
echo "Bundled licensing client in UnityLicensingClient-${VERSION}.zip"

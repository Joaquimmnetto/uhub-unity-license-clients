#!/bin/bash
# Script to extract Unity Licensing Client from Unity Hub macOS .zip package (runs on Linux or macOS).

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: $0 <architecture> [hub_version]" >&2
    echo "Example: $0 arm64" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/extract-common.sh
source "$SCRIPT_DIR/lib/extract-common.sh"

ARCH="$1"
HUB_VERSION="${2:-}"

if [ -z "$HUB_VERSION" ]; then
    HUB_VERSION=$(fetch_latest_macos_hub_version)
    if [ -z "$HUB_VERSION" ]; then
        echo "Could not resolve latest macOS Unity Hub version from $MAC_LATEST_YML_URL" >&2
        exit 1
    fi
fi

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

echo "Extracting macOS ($ARCH) Unity Licensing Client from Unity Hub $HUB_VERSION"
VERSION=$(extract_macos_zip "$HUB_VERSION" "$ARCH" "$WORKDIR" "$PWD")

printf '%s' "$VERSION" > "ulc_version_macos-${ARCH}"
echo "Bundled licensing client in UnityLicensingClient-macOS-${ARCH}-${VERSION}.zip"

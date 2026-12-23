#!/bin/bash
# Shared extraction and version-detection helpers for Unity Licensing Client scripts.
# Compatible with Bash 3.2+ (macOS and Linux).

DEB_REPO_URL="https://hub.unity3d.com/linux/repos/deb"
DEB_PACKAGES_URL="$DEB_REPO_URL/dists/stable/main/binary-amd64/Packages"
MAC_CDN_BASE="https://public-cdn.cloud.unity3d.com/hub/prod"
MAC_LATEST_YML_URL="$MAC_CDN_BASE/latest-mac.yml"

# Downloads the apt Packages index and writes sorted "<hub_version>\t<deb_path>" rows to $1.
fetch_hub_catalog() {
    local output_tsv="$1"
    local packages_file="${output_tsv}.Packages"

    curl -fsSL -o "$packages_file" "$DEB_PACKAGES_URL"
    awk '
        /^Package: unityhub$/ { in_pkg=1; ver=""; fname=""; next }
        in_pkg && /^Version: / { ver=$2; next }
        in_pkg && /^Filename: / { fname=$2; next }
        in_pkg && /^$/ {
            if (ver != "" && fname != "") print ver "\t" fname
            in_pkg=0
        }
        END {
            if (in_pkg && ver != "" && fname != "") print ver "\t" fname
        }
    ' "$packages_file" | sort -t$'\t' -k1,1V -u > "$output_tsv"
    rm -f "$packages_file"
}

# Resolves the latest macOS Unity Hub version from latest-mac.yml.
fetch_latest_macos_hub_version() {
    curl -fsSL "$MAC_LATEST_YML_URL" | awk '/^version:/ { sub(/\r$/, ""); print $2; exit }'
}

detect_linux_client_version() {
    local client_dir="$1"
    local client_exe="$2"
    local version=""
    local deps_json="$client_dir/Unity.Licensing.Client.deps.json"

    if [ -f "$deps_json" ]; then
        version=$(grep -m 1 "Unity.Licensing.Client/" "$deps_json" | sed -n 's/.*Unity\.Licensing\.Client\/\([^"]*\).*/\1/p' || true)
    fi

    # Static fallback for single-file binaries (works on both macOS and Linux).
    if [ -z "$version" ]; then
        version=$(strings "$client_exe" | grep -m 1 -E 'Unity\.Licensing\.Client, Version=[0-9]+\.[0-9]+\.[0-9]+' | sed -n 's/.*Version=\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' || true)
    fi

    if [ -z "$version" ]; then
        version=$(strings "$client_exe" | grep -m 1 -E '^[0-9]+\.[0-9]+\.[0-9]+\+[0-9a-f]{7,}$' | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)+.*/\1/p' || true)
    fi

    if [ -z "$version" ] && [ "$(uname -s)" = "Linux" ]; then
        version=$(DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 "$client_exe" --version | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' || true)
    fi

    printf '%s' "$version"
}

detect_macos_client_version() {
    local client_dir="$1"
    local version=""
    local info_plist
    info_plist="$(dirname "$client_dir")/Info.plist"
    local deps_json="$client_dir/Unity.Licensing.Client.deps.json"

    if [ -f "$info_plist" ]; then
        version=$(awk '/<key>CFBundleShortVersionString<\/key>/{getline; gsub(/.*<string>|<\/string>.*/, ""); sub(/\+.*/, ""); print; exit}' "$info_plist" || true)
    fi

    if [ -z "$version" ] && [ -f "$deps_json" ]; then
        version=$(grep -m 1 "Unity.Licensing.Client/" "$deps_json" | sed -n 's/.*Unity\.Licensing\.Client\/\([^"]*\).*/\1/p' || true)
    fi

    printf '%s' "$version"
}

# Copies $client_dir into $work_dir/$staging_name/ and zips it to $zip_path.
bundle_client_zip() {
    local client_dir="$1"
    local work_dir="$2"
    local staging_name="$3"
    local zip_path="$4"

    local staging_dir="$work_dir/$staging_name"
    rm -rf "$staging_dir"
    mkdir -p "$staging_dir" "$(dirname "$zip_path")"
    cp -R "$client_dir" "$staging_dir/"
    (cd "$work_dir" && zip -qr "$zip_path" "$staging_name")
}

# Extracts only UnityLicensingClient files from data.tar.* when possible (falls back to full extract).
extract_data_tar() {
    local data_tar="$1"
    local extract_dir="$2"
    local tar_args=()

    if tar --version 2>/dev/null | grep -qi "GNU tar"; then
        tar_args=(--wildcards '*UnityLicensingClient*')
    else
        tar_args=('*UnityLicensingClient*')
    fi

    case "$data_tar" in
        *.zst)
            zstd -dc "$data_tar" | tar -xf - -C "$extract_dir" "${tar_args[@]}" 2>/dev/null \
                || zstd -dc "$data_tar" | tar -xf - -C "$extract_dir"
            ;;
        *)
            tar -xf "$data_tar" -C "$extract_dir" "${tar_args[@]}" 2>/dev/null \
                || tar -xf "$data_tar" -C "$extract_dir"
            ;;
    esac
}

# Extracts a Linux .deb into $work_dir, prints ULC version, and optionally bundles zip to $zip_out_dir.
extract_linux_deb() {
    local deb_url="$1"
    local work_dir="$2"
    local zip_out_dir="${3:-}"

    local deb_file="$work_dir/pkg.deb"
    local extract_dir="$work_dir/extracted"
    mkdir -p "$extract_dir"

    curl -fsSL -o "$deb_file" "$deb_url"
    # bsdtar on macOS handles SVR4 trailing-slash member names; GNU ar handles Linux.
    tar -xf "$deb_file" -C "$extract_dir" 2>/dev/null || (cd "$extract_dir" && ar x "$deb_file")

    local data_tar
    data_tar=$(find "$extract_dir" -maxdepth 1 -type f -name 'data.tar.*' | head -n 1 || true)
    if [ -z "$data_tar" ]; then
        echo "Error: data.tar.* not found in $deb_url" >&2
        return 1
    fi

    extract_data_tar "$data_tar" "$extract_dir"

    local client_exe
    client_exe=$(find "$extract_dir" -type f -iname "Unity.Licensing.Client" | head -n 1)
    if [ -z "$client_exe" ]; then
        echo "Error: Unity.Licensing.Client not found in $deb_url" >&2
        return 1
    fi

    local client_dir
    client_dir=$(dirname "$client_exe")
    local version
    version=$(detect_linux_client_version "$client_dir" "$client_exe")
    if [ -z "$version" ]; then
        echo "Error: could not detect Linux licensing client version from $deb_url" >&2
        return 1
    fi

    if [ -n "$zip_out_dir" ]; then
        bundle_client_zip "$client_dir" "$work_dir" "unity_licensing_server" \
            "$zip_out_dir/UnityLicensingClient-${version}.zip"
    fi

    printf '%s' "$version"
}

# Extracts macOS Licensing Client from versioned Unity Hub .zip, bundles zip to $zip_out_dir, and prints version.
extract_macos_zip() {
    local hub_version="$1"
    local arch="$2"
    local work_dir="$3"
    local zip_out_dir="$4"

    local url="$MAC_CDN_BASE/${hub_version}/UnityHubSetup-${hub_version}-${arch}.zip"
    local http_code
    http_code=$(curl -sI -o /dev/null -w "%{http_code}" "$url")
    if [ "$http_code" != "200" ]; then
        echo "Error: macOS archive not available at $url (HTTP $http_code)" >&2
        return 1
    fi

    local archive_file="$work_dir/UnityHubSetup-${hub_version}-${arch}.zip"
    local extract_dir="$work_dir/extracted"
    mkdir -p "$extract_dir"

    curl -fsSL -o "$archive_file" "$url"
    unzip -q "$archive_file" "Unity Hub.app/Contents/Frameworks/UnityLicensingClient_V1.app/*" \
        -x "__MACOSX/*" "*/._*" -d "$extract_dir"

    local client_exe
    client_exe=$(find "$extract_dir" -type f -iname "Unity.Licensing.Client" | head -n 1)
    if [ -z "$client_exe" ]; then
        echo "Error: Unity.Licensing.Client not found in $url" >&2
        return 1
    fi

    local client_dir
    client_dir=$(dirname "$client_exe")
    local version
    version=$(detect_macos_client_version "$client_dir")
    if [ -z "$version" ]; then
        echo "Error: could not detect macOS ($arch) licensing client version from $url" >&2
        return 1
    fi

    bundle_client_zip "$client_dir" "$work_dir" "unity_licensing_server_macos" \
        "$zip_out_dir/UnityLicensingClient-macOS-${arch}-${version}.zip"

    printf '%s' "$version"
}

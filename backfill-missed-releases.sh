#!/bin/bash
# Backfill missed Unity Licensing Client releases by scanning historical Unity Hub packages.
# Runs locally on macOS or Linux and publishes missed releases in chronological / SemVer order.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/extract-common.sh
source "$SCRIPT_DIR/lib/extract-common.sh"

MIN_VERSIONED_MAC_HUB="3.17.1"

DRY_RUN=false
SINCE_HUB=""
TARGET_REF="main"
JOBS=4
WORKDIR=""

# --- CLI & Setup ---

usage() {
    cat <<'EOF'
Usage: ./backfill-missed-releases.sh [options]

Options:
  --dry-run              Scan and print missed releases without publishing
  --since-hub <version>  Oldest Unity Hub version to start scanning from (default: auto)
  --target <ref>         Git ref/commit to attach release tags to (default: main)
  --jobs, -j <N>         Number of parallel Hub extractions per batch (default: 4)
  -h, --help             Show this help message
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --since-hub)
                if [ "$#" -lt 2 ]; then
                    echo "Error: --since-hub requires a version argument." >&2
                    exit 1
                fi
                SINCE_HUB="$2"
                shift 2
                ;;
            --target)
                if [ "$#" -lt 2 ]; then
                    echo "Error: --target requires a git ref argument." >&2
                    exit 1
                fi
                TARGET_REF="$2"
                shift 2
                ;;
            --jobs|-j)
                if [ "$#" -lt 2 ] || ! [[ "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Error: --jobs requires a positive integer." >&2
                    exit 1
                fi
                JOBS="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "Error: unknown argument '$1'" >&2
                usage >&2
                exit 1
                ;;
        esac
    done
}

check_dependencies() {
    local missing=()
    local cmd

    for cmd in curl ar tar unzip zip strings git gh jq zstd; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Error: missing required tools: ${missing[*]}" >&2
        exit 1
    fi
}

cleanup_workdir() {
    local dir="$1"
    local pid

    for pid in $(jobs -p 2>/dev/null || true); do
        kill "$pid" 2>/dev/null || true
    done

    [ -n "$dir" ] && rm -rf "$dir"
}

wait_pids() {
    local pid
    for pid in "$@"; do
        wait "$pid" || true
    done
}

# --- Version & Date Helpers ---

# Returns 0 if SemVer $1 >= $2.
version_gte() {
    local highest
    highest=$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)
    [ "$highest" = "$1" ]
}

# Returns 0 if SemVer $1 > $2 (or if $2 is empty).
version_gt() {
    [ -z "$2" ] || { [ "$1" != "$2" ] && version_gte "$1" "$2"; }
}

iso_to_epoch() {
    local ts="$1"
    if date -u -d "$ts" +%s >/dev/null 2>&1; then
        date -u -d "$ts" +%s
    else
        LC_ALL=C date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$ts" +%s
    fi
}

http_date_to_epoch() {
    local ts="$1"
    if date -u -d "$ts" +%s >/dev/null 2>&1; then
        date -u -d "$ts" +%s
    else
        LC_ALL=C date -u -j -f "%a, %d %b %Y %H:%M:%S %Z" "$ts" +%s
    fi
}

epoch_to_iso() {
    local epoch="$1"
    if date -u -d "@$epoch" +"%Y-%m-%dT%H:%M:%SZ" >/dev/null 2>&1; then
        date -u -d "@$epoch" +"%Y-%m-%dT%H:%M:%SZ"
    else
        date -u -r "$epoch" +"%Y-%m-%dT%H:%M:%SZ"
    fi
}

fetch_last_modified() {
    local url="$1"
    curl -sIL "$url" | awk 'tolower($0) ~ /^last-modified:/ {sub(/^[^:]*:[[:space:]]*/, ""); sub(/\r$/, ""); val=$0} END {print val}'
}

# --- Discovery ---

fetch_existing_releases() {
    local out_json="$1"
    local out_tags="$2"

    echo "Fetching existing GitHub releases..."
    gh release list --limit 1000 --json tagName,publishedAt > "$out_json"
    jq -r '.[].tagName' "$out_json" > "$out_tags"

    local count
    count=$(wc -l < "$out_tags" | tr -d ' ')
    echo "Found $count existing release(s)."
}

get_earliest_release_epoch() {
    local releases_json="$1"
    local earliest_iso

    earliest_iso=$(jq -r 'if length > 0 then (map(.publishedAt) | sort | first) else "" end' "$releases_json")
    if [ -z "$earliest_iso" ]; then
        printf '0'
        return 0
    fi

    iso_to_epoch "$earliest_iso"
}

get_highest_semver() {
    local tags_file="$1"
    if [ ! -s "$tags_file" ]; then
        printf ''
        return 0
    fi

    sort -V "$tags_file" | tail -n 1
}

fetch_candidate_date_worker() {
    local hub_ver="$1"
    local deb_path="$2"
    local out_file="$3"

    local lm_header
    lm_header=$(fetch_last_modified "$DEB_REPO_URL/$deb_path" </dev/null)
    [ -z "$lm_header" ] && return 0

    local lm_epoch
    lm_epoch=$(http_date_to_epoch "$lm_header")
    local lm_iso
    lm_iso=$(epoch_to_iso "$lm_epoch")

    printf '%s\t%s\t%s\t%s\n' "$hub_ver" "$deb_path" "$lm_epoch" "$lm_iso" > "$out_file"
}

filter_hub_candidates() {
    local catalog_tsv="$1"
    local min_hub="$2"
    local cutoff_epoch="$3"
    local jobs="$4"
    local head_dir="$5"
    local out_candidates="$6"

    echo "Filtering Unity Hub versions (starting at >= $min_hub, parallelism=$jobs)..."
    mkdir -p "$head_dir"

    local idx=0
    local pids=()
    local hub_ver deb_path

    while IFS=$'\t' read -r hub_ver deb_path <&3; do
        if ! version_gte "$hub_ver" "$min_hub"; then
            continue
        fi

        idx=$((idx + 1))
        local padded_idx
        padded_idx=$(printf '%04d' "$idx")

        fetch_candidate_date_worker "$hub_ver" "$deb_path" "$head_dir/${padded_idx}.tsv" &
        pids+=("$!")

        if [ "${#pids[@]}" -ge "$jobs" ]; then
            wait_pids "${pids[@]}"
            pids=()
        fi
    done 3< "$catalog_tsv"

    if [ "${#pids[@]}" -gt 0 ]; then
        wait_pids "${pids[@]}"
    fi

    : > "$out_candidates"
    local result_file lm_epoch lm_iso

    for result_file in "$head_dir"/*.tsv; do
        [ -f "$result_file" ] || continue
        IFS=$'\t' read -r hub_ver deb_path lm_epoch lm_iso < "$result_file"

        if [ "$cutoff_epoch" -gt 0 ] && [ "$lm_epoch" -lt "$cutoff_epoch" ]; then
            continue
        fi

        printf '%s\t%s\t%s\n' "$hub_ver" "$deb_path" "$lm_iso" >> "$out_candidates"
    done
}

# --- Scanning ---

# Probes one Hub .deb in parallel, writes result metadata, and optionally caches its Linux zip.
probe_hub_worker() {
    local idx="$1"
    local hub_ver="$2"
    local deb_path="$3"
    local lm_iso="$4"
    local existing_tags="$5"
    local cache_zips="$6"
    local work_dir="$7"
    local results_dir="$8"
    local linux_cache="$9"

    local probe_dir="$work_dir/probe_${idx}_${hub_ver}"
    local result_file="$results_dir/${idx}.tsv"
    mkdir -p "$probe_dir"

    local ulc_ver=""
    if ulc_ver=$(extract_linux_deb "$DEB_REPO_URL/$deb_path" "$probe_dir" </dev/null 2>"$probe_dir/err.log"); then
        printf 'OK\t%s\t%s\t%s\t%s\n' "$hub_ver" "$deb_path" "$lm_iso" "$ulc_ver" > "$result_file"

        if [ "$cache_zips" = true ] && ! grep -qxF "$ulc_ver" "$existing_tags"; then
            local client_exe
            client_exe=$(find "$probe_dir/extracted" -type f -iname "Unity.Licensing.Client" | head -n 1)
            local client_dir
            client_dir=$(dirname "$client_exe")

            bundle_client_zip "$client_dir" "$probe_dir" "unity_licensing_server" \
                "$linux_cache/$hub_ver/UnityLicensingClient-${ulc_ver}.zip"
        fi
    else
        printf 'ERR\t%s\t%s\t%s\t\n' "$hub_ver" "$deb_path" "$lm_iso" > "$result_file"
    fi

    rm -rf "$probe_dir"
}

process_scan_batch() {
    local results_dir="$1"
    local existing_tags="$2"
    local linux_cache="$3"
    local seen_file="$4"
    local missed_file="$5"
    shift 5

    local b_idx r_file status hub_ver deb_path lm_iso ulc_ver

    for b_idx in "$@"; do
        r_file="$results_dir/${b_idx}.tsv"
        [ -f "$r_file" ] || continue

        IFS=$'\t' read -r status hub_ver deb_path lm_iso ulc_ver < "$r_file"
        if [ "$status" != "OK" ] || [ -z "$ulc_ver" ]; then
            echo "  [skip]   Hub $hub_ver ($lm_iso): extraction failed" >&2
            continue
        fi

        if grep -qxF "$ulc_ver" "$existing_tags"; then
            echo "  [exists] Hub $hub_ver ($lm_iso) -> ULC $ulc_ver"
        elif grep -qxF "$ulc_ver" "$seen_file"; then
            echo "  [dup]    Hub $hub_ver ($lm_iso) -> ULC $ulc_ver (already mapped to earlier Hub)"
            rm -rf "$linux_cache/$hub_ver"
        else
            echo "  [MISSED] Hub $hub_ver ($lm_iso) -> ULC $ulc_ver"
            printf '%s\n' "$ulc_ver" >> "$seen_file"
            printf '%s\t%s\t%s\t%s\n' "$ulc_ver" "$hub_ver" "$deb_path" "$lm_iso" >> "$missed_file"
        fi
    done
}

scan_for_missed_releases() {
    local candidates_tsv="$1"
    local existing_tags="$2"
    local jobs="$3"
    local cache_zips="$4"
    local work_dir="$5"
    local linux_cache="$6"
    local out_missed_tsv="$7"

    local candidate_count
    candidate_count=$(wc -l < "$candidates_tsv" | tr -d ' ')
    echo "Scanning $candidate_count Unity Hub version(s) in batches of $jobs..."

    local results_dir="$work_dir/scan_results"
    local seen_file="$work_dir/seen_missed.txt"
    local raw_missed="$work_dir/missed_raw.tsv"
    mkdir -p "$results_dir" "$linux_cache"
    : > "$seen_file"
    : > "$raw_missed"

    local scan_idx=0
    local pids=()
    local batch_indices=()
    local hub_ver deb_path lm_iso

    while IFS=$'\t' read -r hub_ver deb_path lm_iso <&3; do
        scan_idx=$((scan_idx + 1))
        local padded_idx
        padded_idx=$(printf '%04d' "$scan_idx")

        probe_hub_worker "$padded_idx" "$hub_ver" "$deb_path" "$lm_iso" \
            "$existing_tags" "$cache_zips" "$work_dir" "$results_dir" "$linux_cache" &
        pids+=("$!")
        batch_indices+=("$padded_idx")

        if [ "${#pids[@]}" -ge "$jobs" ]; then
            wait_pids "${pids[@]}"
            process_scan_batch "$results_dir" "$existing_tags" "$linux_cache" "$seen_file" "$raw_missed" "${batch_indices[@]}"
            pids=()
            batch_indices=()
        fi
    done 3< "$candidates_tsv"

    if [ "${#pids[@]}" -gt 0 ]; then
        wait_pids "${pids[@]}"
        process_scan_batch "$results_dir" "$existing_tags" "$linux_cache" "$seen_file" "$raw_missed" "${batch_indices[@]}"
    fi

    sort -t$'\t' -k1,1V "$raw_missed" > "$out_missed_tsv"
}

# --- Publishing ---

print_publish_plan() {
    local missed_tsv="$1"
    local highest_semver="$2"

    echo ""
    echo "Missed releases to publish (in ascending SemVer order):"

    local sim_highest="$highest_semver"
    local ulc_ver hub_ver deb_path lm_iso

    while IFS=$'\t' read -r ulc_ver hub_ver deb_path lm_iso; do
        local is_latest="false"
        if version_gt "$ulc_ver" "$sim_highest"; then
            is_latest="true"
            sim_highest="$ulc_ver"
        fi
        echo "  - $ulc_ver (from Unity Hub $hub_ver, date $lm_iso, latest=$is_latest)"
    done < "$missed_tsv"
}

publish_single_release() {
    local ulc_ver="$1"
    local hub_ver="$2"
    local deb_path="$3"
    local lm_iso="$4"
    local target_commit="$5"
    local is_latest="$6"
    local linux_cache="$7"
    local work_dir="$8"

    echo ""
    echo "Publishing Unity Licensing Client $ulc_ver (from Unity Hub $hub_ver, $lm_iso)..."

    local art_dir="$work_dir/artifacts/$ulc_ver"
    mkdir -p "$art_dir"

    local linux_zip="$linux_cache/$hub_ver/UnityLicensingClient-${ulc_ver}.zip"
    if [ ! -f "$linux_zip" ]; then
        local linux_dir="$work_dir/linux_${ulc_ver}"
        mkdir -p "$linux_dir"
        extract_linux_deb "$DEB_REPO_URL/$deb_path" "$linux_dir" "$art_dir" </dev/null >/dev/null
        linux_zip="$art_dir/UnityLicensingClient-${ulc_ver}.zip"
        rm -rf "$linux_dir"
    fi

    local mac_x64_dir="$work_dir/mac_x64_${ulc_ver}"
    local mac_arm64_dir="$work_dir/mac_arm64_${ulc_ver}"
    mkdir -p "$mac_x64_dir" "$mac_arm64_dir"

    # Extract macOS x64 and arm64 in parallel.
    (extract_macos_zip "$hub_ver" "x64" "$mac_x64_dir" "$art_dir" </dev/null > "$mac_x64_dir/ver.txt") &
    local pid_x64=$!
    (extract_macos_zip "$hub_ver" "arm64" "$mac_arm64_dir" "$art_dir" </dev/null > "$mac_arm64_dir/ver.txt") &
    local pid_arm64=$!
    wait "$pid_x64"
    wait "$pid_arm64"

    local mac_x64_ver
    mac_x64_ver=$(cat "$mac_x64_dir/ver.txt")
    local mac_arm64_ver
    mac_arm64_ver=$(cat "$mac_arm64_dir/ver.txt")

    local mac_x64_zip="$art_dir/UnityLicensingClient-macOS-x64-${mac_x64_ver}.zip"
    local mac_arm64_zip="$art_dir/UnityLicensingClient-macOS-arm64-${mac_arm64_ver}.zip"

    # Create a backdated annotated tag so GitHub orders releases chronologically.
    if ! git rev-parse -q --verify "refs/tags/$ulc_ver" >/dev/null 2>&1; then
        GIT_COMMITTER_DATE="$lm_iso" git tag -a "$ulc_ver" \
            -m "Unity Licensing Client $ulc_ver (from Unity Hub $hub_ver)" \
            "$target_commit"
    fi
    git push origin "refs/tags/$ulc_ver" </dev/null

    local notes_file="$art_dir/release_notes.md"
    cat > "$notes_file" <<EOF
# Unity Licensing Client $ulc_ver

Extracted Unity Licensing Client binaries from Unity Hub $hub_ver:
- Linux: $ulc_ver
- macOS x64: $mac_x64_ver
- macOS arm64: $mac_arm64_ver
EOF

    gh release create "$ulc_ver" \
        --title "Unity Licensing Client $ulc_ver" \
        --notes-file "$notes_file" \
        --latest="$is_latest" \
        "$linux_zip" "$mac_x64_zip" "$mac_arm64_zip" </dev/null

    rm -rf "$mac_x64_dir" "$mac_arm64_dir" "$art_dir" "$linux_cache/$hub_ver"
}

publish_missed_releases() {
    local missed_tsv="$1"
    local highest_semver="$2"
    local target_commit="$3"
    local linux_cache="$4"
    local work_dir="$5"

    local current_highest="$highest_semver"
    local ulc_ver hub_ver deb_path lm_iso

    while IFS=$'\t' read -r ulc_ver hub_ver deb_path lm_iso <&3; do
        local is_latest="false"
        if version_gt "$ulc_ver" "$current_highest"; then
            is_latest="true"
            current_highest="$ulc_ver"
        fi

        publish_single_release "$ulc_ver" "$hub_ver" "$deb_path" "$lm_iso" \
            "$target_commit" "$is_latest" "$linux_cache" "$work_dir"
    done 3< "$missed_tsv"
}

# --- Entrypoint ---

main() {
    parse_args "$@"
    check_dependencies

    WORKDIR=$(mktemp -d)
    trap 'cleanup_workdir "$WORKDIR"' EXIT

    local releases_json="$WORKDIR/releases.json"
    local existing_tags="$WORKDIR/existing_tags.txt"
    fetch_existing_releases "$releases_json" "$existing_tags"

    local earliest_epoch
    earliest_epoch=$(get_earliest_release_epoch "$releases_json")
    local highest_semver
    highest_semver=$(get_highest_semver "$existing_tags")

    if [ -n "$highest_semver" ]; then
        echo "Earliest existing release: $(epoch_to_iso "$earliest_epoch") | Highest existing version: $highest_semver"
    fi

    echo "Fetching Unity Hub package catalog..."
    local catalog_tsv="$WORKDIR/catalog.tsv"
    fetch_hub_catalog "$catalog_tsv"

    local min_hub="${SINCE_HUB:-$MIN_VERSIONED_MAC_HUB}"
    local cutoff_epoch="$earliest_epoch"
    [ -n "$SINCE_HUB" ] && cutoff_epoch=0

    local candidates_tsv="$WORKDIR/candidates.tsv"
    filter_hub_candidates "$catalog_tsv" "$min_hub" "$cutoff_epoch" "$JOBS" "$WORKDIR/head_results" "$candidates_tsv"

    local cache_zips=true
    [ "$DRY_RUN" = true ] && cache_zips=false

    local linux_cache="$WORKDIR/linux_cache"
    local missed_tsv="$WORKDIR/missed.tsv"
    scan_for_missed_releases "$candidates_tsv" "$existing_tags" "$JOBS" "$cache_zips" "$WORKDIR" "$linux_cache" "$missed_tsv"

    if [ ! -s "$missed_tsv" ]; then
        echo "No missed Unity Licensing Client releases found."
        return 0
    fi

    print_publish_plan "$missed_tsv" "$highest_semver"

    if [ "$DRY_RUN" = true ]; then
        echo ""
        echo "Dry run complete. No tags or releases were created."
        return 0
    fi

    local target_commit
    target_commit=$(git rev-parse --verify "$TARGET_REF")
    publish_missed_releases "$missed_tsv" "$highest_semver" "$target_commit" "$linux_cache" "$WORKDIR"

    echo ""
    echo "Backfill complete."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi

# Unofficial Unity Licensing Client Releases

This project extracts standalone **Unity Licensing Client** binaries from official Unity Hub packages and publishes them as
versioned [GitHub Releases][releases].

Unity bundles the Unity Licensing Client inside Unity Hub rather than distributing versioned standalone archives for
headless servers, CI/CD runners, or build agents. This repository automates extracting those binaries and repacking them
into platform-specific `.zip` archives for:

- **Linux (`x64`)** — extracted from Unity's official Debian repository
- **macOS (`x64`)** — extracted from Unity's official macOS Unity Hub CDN
- **macOS (`arm64`)** — extracted from Unity's official macOS Unity Hub CDN

## Downloading Releases

Pre-built archives are available on the [Releases][releases] page, tagged by the Unity Licensing Client version (for
example, `1.19.0`).

| Platform | Architecture | Asset Filename                                   | Top-Level Directory             |
| -------- | ------------ | ------------------------------------------------ | ------------------------------- |
| Linux    | x64 (amd64)  | `UnityLicensingClient-<version>.zip`             | `unity_licensing_server/`       |
| macOS    | x64 (Intel)  | `UnityLicensingClient-macOS-x64-<version>.zip`   | `unity_licensing_server_macos/` |
| macOS    | arm64        | `UnityLicensingClient-macOS-arm64-<version>.zip` | `unity_licensing_server_macos/` |

Each archive contains the `Unity.Licensing.Client` executable along with its bundled runtime files.

### Download with `curl`

Download a specific version (replace `1.19.0` with your target release tag):

```bash
VERSION="1.19.0"
BASE_URL="https://github.com/Joaquimmnetto/uhub-unity-license-clients/releases/download/${VERSION}"

# Linux (x64)
curl -fsSLO "${BASE_URL}/UnityLicensingClient-${VERSION}.zip"

# macOS (arm64)
curl -fsSLO "${BASE_URL}/UnityLicensingClient-macOS-arm64-${VERSION}.zip"

# macOS (x64)
curl -fsSLO "${BASE_URL}/UnityLicensingClient-macOS-x64-${VERSION}.zip"
```

### Download with GitHub CLI (`gh`)

Download from the latest release without hardcoding a version number:

```bash
# Linux (x64)
gh release download --repo Joaquimmnetto/uhub-unity-license-clients --pattern 'UnityLicensingClient-[0-9]*.zip'

# macOS (arm64)
gh release download --repo Joaquimmnetto/uhub-unity-license-clients --pattern 'UnityLicensingClient-macOS-arm64-*.zip'

# macOS (x64)
gh release download --repo Joaquimmnetto/uhub-unity-license-clients --pattern 'UnityLicensingClient-macOS-x64-*.zip'
```

## Automated Releases

A GitHub Actions workflow runs automatically every **Sunday at 03:00 UTC** and can also be triggered manually from the
**Actions** tab (`workflow_dispatch`).

On each run, the workflow:

1. Downloads the latest Unity Hub packages for Linux, macOS `x64`, and macOS `arm64`.
2. Extracts the Unity Licensing Client from each package and detects its version.
3. Checks whether a GitHub Release already exists for the detected version (using the Linux client version as the tag).
4. Creates a new GitHub Release with all three `.zip` archives if that version has not been published yet.

## Running Locally

All scripts run on **macOS** and **Linux** (Bash 3.2+).

### Prerequisites

- **Extraction scripts**: `curl`, `tar`, `unzip`, `zip`, `zstd`, and `binutils` (`ar`, `strings`)
- **Backfill script**: all of the above, plus `git`, `jq`, and an authenticated GitHub CLI (`gh`) with push and release
  permissions on the repository

### Extract the Latest Linux Client

```bash
./extract-license-server-linux.sh
```

This fetches the latest `unityhub` `.deb` package, creates `UnityLicensingClient-<version>.zip` in the current directory,
and writes the detected version to `ulc_version_linux`.

### Extract a macOS Client

Specify the target architecture (`arm64` or `x64`), and optionally a specific Unity Hub version (defaults to the latest
published macOS Unity Hub release):

```bash
# Latest Unity Hub
./extract-license-server-macos.sh arm64
./extract-license-server-macos.sh x64

# Specific Unity Hub version
./extract-license-server-macos.sh arm64 3.17.1
```

This creates `UnityLicensingClient-macOS-<arch>-<version>.zip` in the current directory and writes the detected version to
`ulc_version_macos-<arch>`.

### Backfill Missed Releases

If Unity Hub shipped a new Unity Licensing Client version between scheduled workflow runs, you can scan historical Unity
Hub packages and publish any missing releases locally.

Preview what would be published without creating tags or releases:

```bash
./backfill-missed-releases.sh --dry-run
```

Publish all missed releases:

```bash
./backfill-missed-releases.sh
```

Missed releases are published in ascending SemVer order with annotated tags backdated to each Hub package's `Last-Modified`
timestamp so GitHub displays releases chronologically. A backfilled release is only marked as **Latest** on GitHub if its
version is higher than every existing release.

#### Backfill Options

- `--dry-run` — Scan historical Unity Hub packages and print missed releases without pushing tags or publishing.
- `--since-hub <version>` — Oldest Unity Hub version to start scanning from. By default, scanning starts at `3.17.1` and
  skips Hub packages older than the earliest existing GitHub Release; passing `--since-hub` removes that date cutoff.
- `--target <ref>` — Git ref or commit to attach created release tags to (default: `main`).
- `--jobs`, `-j <N>` — Number of parallel Unity Hub extractions per batch (default: `4`).
- `-h`, `--help` — Print usage information and exit.

## Disclaimer

This is an unofficial community-maintained project and is not affiliated with, sponsored by, or endorsed by Unity
Technologies. All distributed binaries are extracted unmodified from Unity's official Unity Hub distribution channels.

[releases]: https://github.com/Joaquimmnetto/uhub-unity-license-clients/releases

#!/usr/bin/env bash
set -euo pipefail

#
# install-workloads.sh
#
# Installs unpublished .NET workloads (iOS, Android, MAUI, etc.) from a darc channel.
#
# This script:
#   1. Optionally downloads a specific (possibly unpublished) .NET SDK from the channel.
#   2. Checks the dotnet-workloads NuGet feed for a workload set package.
#   3. If found: installs workloads using 'dotnet workload install --version ... --source ...'
#   4. If not:   constructs a rollback file from individual repo builds and installs with that.
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTNET_DIR=""
CHANNEL=""
DOWNLOAD_DOTNET=true
WORKLOADS=(maui ios android maccatalyst macos tvos)
SDK_BAND=""
VERBOSE=false

# ── Helpers ────────────────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

info ()    { echo -e "${CYAN}▸${NC} $*"; }
success () { echo -e "${GREEN}✓${NC} $*"; }
warn ()    { echo -e "${YELLOW}⚠${NC} $*"; }
error ()   { echo -e "${RED}✗${NC} $*" >&2; }
header ()  { echo -e "\n${BOLD}── $* ──${NC}\n"; }

die () { error "$@"; exit 1; }

# Run a command, showing it first.
run () {
    echo -e "${CYAN}  \$ $*${NC}"
    "$@"
}

# ── Usage ──────────────────────────────────────────────────────────────────────

usage () {
    cat <<EOF
Usage: $(basename "$0") --channel <channel> [options]

Installs unpublished .NET workloads from a darc channel.

Required:
  --channel <name>      The darc channel to use (e.g. ".NET 10").

Options:
  --no-download-dotnet  Use the current .NET SDK instead of downloading one
                        from the channel.
  --dotnet-dir <dir>    Directory for the downloaded SDK (default: .dotnet).
  --workloads <list>    Comma-separated list of workloads to install
                        (default: maui,ios,android,maccatalyst,macos,tvos).
  --verbose             Show detailed darc/dotnet output.
  -h, --help            Show this help message.

Examples:
  # Download .NET and install workloads from ".NET 10":
  $(basename "$0") --channel ".NET 10"

  # Use existing .NET instead of downloading:
  $(basename "$0") --channel ".NET 10" --no-download-dotnet

  # Install only ios and maui:
  $(basename "$0") --channel ".NET 10" --workloads ios,maui
EOF
    exit 0
}

# ── Argument parsing ───────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --channel)      CHANNEL="$2"; shift 2 ;;
        --no-download-dotnet) DOWNLOAD_DOTNET=false; shift ;;
        --dotnet-dir)   DOTNET_DIR="$2"; shift 2 ;;
        --workloads)    IFS=',' read -ra WORKLOADS <<< "$2"; shift 2 ;;
        --verbose)      VERBOSE=true; shift ;;
        -h|--help)      usage ;;
        *)              die "Unknown option: $1" ;;
    esac
done

[[ -n "$CHANNEL" ]] || die "Missing required --channel argument. Use --help for usage."

if [[ -z "$DOTNET_DIR" ]]; then
    if $DOWNLOAD_DOTNET; then
        DOTNET_DIR="$SCRIPT_DIR/.dotnet"
    fi
fi

# ── Prerequisites ──────────────────────────────────────────────────────────────

command -v darc >/dev/null 2>&1 || die "darc is not installed. Install it with: dotnet tool install --global Microsoft.DotNet.Darc"
command -v jq   >/dev/null 2>&1 || die "jq is not installed. Install it with: brew install jq (or apt-get install jq)"

if ! $DOWNLOAD_DOTNET; then
    command -v dotnet >/dev/null 2>&1 || die "dotnet is not installed and --download-dotnet was not specified."
fi

# ── Resolve the .NET major version from the channel name ───────────────────────

# Extract the .NET major version from the channel name (e.g. ".NET 10" → 10).
DOTNET_MAJOR=$(echo "$CHANNEL" | grep -oE '[0-9]+' | head -1)
[[ -n "$DOTNET_MAJOR" ]] || die "Could not determine .NET major version from channel '$CHANNEL'."

info "Channel:           $CHANNEL"
info ".NET major version: $DOTNET_MAJOR"
info "Workloads:         ${WORKLOADS[*]}"
echo

# ── Helper: collect NuGet feeds from a BAR build ──────────────────────────────

# Given a BAR build ID, prints all public NuGet feed URLs from the build's assets.
collect_feeds_from_build () {
    local build_id="$1"
    darc get-asset --build "$build_id" --output-format json 2>/dev/null \
        | jq -r '.[].locations[]' \
        | grep 'nuget/v3/index.json' \
        | grep -v 'dev.azure.com/dnceng/internal' \
        | sort -u
}

# Given a BAR build JSON object (from darc get-latest-build), fetches the
# NuGet.config from the build's commit on GitHub, and prints all public NuGet
# feed URLs that reference dotnet/macios, dotnet/android, or dotnet/maui
# (i.e. darc-pub-dotnet-{macios,android,maui}-* feeds).
collect_feeds_from_nuget_config () {
    local build_json="$1"
    local repo_url commit owner_repo raw_url nuget_config
    repo_url=$(echo "$build_json" | jq -r '.repository // empty')
    commit=$(echo "$build_json" | jq -r '.commit // empty')
    [[ -n "$repo_url" && -n "$commit" ]] || return 0
    # Extract owner/repo from https://github.com/dotnet/macios
    owner_repo=$(echo "$repo_url" | sed -E 's|https://github.com/||')
    raw_url="https://raw.githubusercontent.com/${owner_repo}/${commit}/NuGet.config"
    nuget_config=$(curl -sfL "$raw_url" 2>/dev/null) || return 0
    # Extract feed URLs from <add ... value="..." /> elements that match the target repos.
    echo "$nuget_config" \
        | grep -oE 'value="https://[^"]+nuget/v3/index\.json"' \
        | sed -E 's/^value="//; s/"$//' \
        | grep -E 'darc-pub-dotnet-(macios|android|maui)' \
        | grep -v 'dev.azure.com/dnceng/internal' \
        | sort -u
}

# Given a BAR build ID, prints manifest entries (non-MSI, non-symbol) of the form:
#   ManifestId Version
collect_manifests_from_build () {
    local build_id="$1"
    darc get-asset --build "$build_id" --output-format json 2>/dev/null \
        | jq -r '.[] | select(
            (.name | test("Manifest-[0-9]+\\.[0-9]+\\.[0-9]+$")) and
            (.name | test("Msi|symbol"; "i") | not)
          ) | "\(.name) \(.version)"'
}

# ── Step 1: Optionally download .NET SDK ───────────────────────────────────────

DOTNET_CMD="dotnet"

if $DOWNLOAD_DOTNET; then
    header "Step 1: Downloading .NET SDK from channel"

    info "Finding latest dotnet/dotnet build on channel '$CHANNEL' …"
    DOTNET_BUILD_JSON=$(darc get-latest-build --repo dotnet/dotnet --channel "$CHANNEL" --output-format json 2>/dev/null)

    # get-latest-build returns an array; pick the first entry.
    DOTNET_BUILD_ID=$(echo "$DOTNET_BUILD_JSON" | jq -r '.[0].id')
    [[ "$DOTNET_BUILD_ID" != "null" && -n "$DOTNET_BUILD_ID" ]] \
        || die "No dotnet/dotnet build found on channel '$CHANNEL'."

    success "Found dotnet/dotnet build $DOTNET_BUILD_ID"

    info "Querying build assets to determine SDK version …"
    # We look for non-source-build tar.gz assets (prefixed with "Sdk/") to get the
    # public version. The path contains the internal version needed for downloads.
    SDK_ASSET_JSON=$(darc get-asset --build "$DOTNET_BUILD_ID" --output-format json 2>/dev/null \
        | jq '[.[] | select(.name | test("^Sdk/.*dotnet-sdk-.*\\.tar\\.gz$")) | select(.name | test("sha512|pgo") | not)]')

    SDK_PUBLIC_VERSION=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].version')
    SDK_FULL_NAME=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].name')
    [[ "$SDK_PUBLIC_VERSION" != "null" && -n "$SDK_PUBLIC_VERSION" ]] \
        || die "Could not find SDK version from build $DOTNET_BUILD_ID."

    # Extract the internal version from the path: Sdk/<internal-version>/dotnet-sdk-...
    SDK_INTERNAL_VERSION=$(echo "$SDK_FULL_NAME" | sed -E 's|^Sdk/([^/]+)/.*|\1|')
    if [[ -z "$SDK_INTERNAL_VERSION" ]]; then
        SDK_INTERNAL_VERSION="$SDK_PUBLIC_VERSION"
    fi

    # Determine the public CI feed URL from the build's assets.
    CI_FEED=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].locations[]' | grep 'ci.dot.net/public' | head -1 || true)
    if [[ -z "$CI_FEED" ]]; then
        CI_FEED="https://ci.dot.net/public"
    fi

    success "SDK version: $SDK_PUBLIC_VERSION (internal: $SDK_INTERNAL_VERSION)"
    info "Public CI feed: $CI_FEED"

    # Determine OS and architecture for the download URL.
    OS_NAME=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m)
    case "$OS_NAME" in
        darwin) OS_RID="osx" ;;
        linux)  OS_RID="linux" ;;
        *)      die "Unsupported OS: $OS_NAME" ;;
    esac
    case "$ARCH" in
        x86_64)  ARCH_RID="x64" ;;
        aarch64|arm64) ARCH_RID="arm64" ;;
        *)       die "Unsupported architecture: $ARCH" ;;
    esac

    TARBALL_NAME="dotnet-sdk-${SDK_PUBLIC_VERSION}-${OS_RID}-${ARCH_RID}.tar.gz"
    DOWNLOAD_URL="${CI_FEED}/Sdk/${SDK_INTERNAL_VERSION}/${TARBALL_NAME}"

    mkdir -p "$DOTNET_DIR"
    TARBALL_PATH="$SCRIPT_DIR/$TARBALL_NAME"

    if [[ -f "$TARBALL_PATH" ]]; then
        info "Using cached $TARBALL_NAME (already downloaded)."
    else
        info "Downloading $TARBALL_NAME …"
        info "URL: $DOWNLOAD_URL"

        if ! curl -fSL --retry 3 -o "$TARBALL_PATH" "$DOWNLOAD_URL"; then
            warn "Direct download failed; trying dotnet-install.sh …"
            rm -f "$TARBALL_PATH"
            # Fallback: use dotnet-install.sh with a custom feed
            INSTALL_SCRIPT="$DOTNET_DIR/dotnet-install.sh"
            curl -fSL -o "$INSTALL_SCRIPT" https://dot.net/v1/dotnet-install.sh
            chmod +x "$INSTALL_SCRIPT"
            run "$INSTALL_SCRIPT" --version "$SDK_INTERNAL_VERSION" --install-dir "$DOTNET_DIR" \
                --azure-feed "$CI_FEED" --no-path
            TARBALL_PATH=""  # no tarball to extract
        else
            success "Downloaded $TARBALL_NAME"
        fi
    fi

    if [[ -n "$TARBALL_PATH" && -f "$TARBALL_PATH" ]]; then
        info "Extracting to $DOTNET_DIR …"
        tar -xzf "$TARBALL_PATH" -C "$DOTNET_DIR"
        success "Extracted SDK to $DOTNET_DIR"
    fi

    DOTNET_CMD="$DOTNET_DIR/dotnet"
    [[ -x "$DOTNET_CMD" ]] || die "dotnet binary not found at $DOTNET_CMD after extraction."

    # Determine the SDK band from the SDK version.
    # The numeric part is always the first three dot-separated numbers (e.g. "11.0.100").
    SDK_VERSION_NUMERIC=$(echo "$SDK_PUBLIC_VERSION" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+')
    # Compute the SDK band: replace the last two digits with "00" (e.g. "10.0.106" → "10.0.100").
    SDK_BAND=$(echo "$SDK_VERSION_NUMERIC" | sed -E 's/[0-9]{2}$/00/')
    # For preview/rc SDKs, append the qualifier (e.g. "11.0.100-preview.2.26122.107" → band "11.0.100-preview.2").
    SDK_PRERELEASE_QUALIFIER=$(echo "$SDK_PUBLIC_VERSION" | sed -nE 's/^[0-9]+\.[0-9]+\.[0-9]+-(preview\.[0-9]+|rc\.[0-9]+).*/\1/p')
    if [[ -n "$SDK_PRERELEASE_QUALIFIER" ]]; then
        SDK_BAND="${SDK_BAND}-${SDK_PRERELEASE_QUALIFIER}"
    fi
    success "SDK band: $SDK_BAND"
    echo

    info "Installed SDK version:"
    "$DOTNET_CMD" --version
    echo
else
    header "Step 1: Using existing .NET SDK"
    if [[ -n "$DOTNET_DIR" ]]; then
        DOTNET_CMD="$DOTNET_DIR/dotnet"
        [[ -x "$DOTNET_CMD" ]] || die "dotnet not found at $DOTNET_CMD"
    fi
    SDK_VERSION=$("$DOTNET_CMD" --version)
    SDK_PUBLIC_VERSION="$SDK_VERSION"
    SDK_VERSION_NUMERIC=$(echo "$SDK_VERSION" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+')
    SDK_BAND=$(echo "$SDK_VERSION_NUMERIC" | sed -E 's/[0-9]{2}$/00/')
    SDK_PRERELEASE_QUALIFIER=$(echo "$SDK_VERSION" | sed -nE 's/^[0-9]+\.[0-9]+\.[0-9]+-(preview\.[0-9]+|rc\.[0-9]+).*/\1/p')
    if [[ -n "$SDK_PRERELEASE_QUALIFIER" ]]; then
        SDK_BAND="${SDK_BAND}-${SDK_PRERELEASE_QUALIFIER}"
    fi
    info "SDK version: $SDK_VERSION"
    info "SDK band:    $SDK_BAND"
    echo
fi

# ── Step 2: Check dotnet-workloads feed for a workload set package ─────────────

header "Step 2: Checking for workload set package"

WORKLOADS_FEED="https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-workloads/nuget/v3/index.json"
WORKLOADS_FLAT2="https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-workloads/nuget/v3/flat2"

# The workload set NuGet package name includes the SDK band.
WORKLOAD_PKG_NAME="Microsoft.NET.Workloads.${SDK_BAND}"
info "Checking feed for package '$WORKLOAD_PKG_NAME' …"

# Query the NuGet v3 flat2 API for available versions.
PKG_NAME_LOWER=$(echo "$WORKLOAD_PKG_NAME" | tr '[:upper:]' '[:lower:]')
VERSIONS_JSON=$(curl -sfL "${WORKLOADS_FLAT2}/${PKG_NAME_LOWER}/index.json" 2>/dev/null || echo '{"versions":[]}')
AVAILABLE_VERSIONS=$(echo "$VERSIONS_JSON" | jq -r '.versions[]' 2>/dev/null || true)

# Use the last (latest) version available for this package on the feed.
MATCHED_VERSION=$(echo "$AVAILABLE_VERSIONS" | tail -1)
[[ "$MATCHED_VERSION" == "" ]] && MATCHED_VERSION=""

if [[ -n "$MATCHED_VERSION" ]]; then
    success "Found workload set package: ${WORKLOAD_PKG_NAME} v${MATCHED_VERSION}"
    USE_WORKLOAD_SET_PACKAGE=true
else
    warn "No workload set package found for '${WORKLOAD_PKG_NAME}'."
    USE_WORKLOAD_SET_PACKAGE=false
fi

echo

# ── Step 3: Install workloads ─────────────────────────────────────────────────

REPOS=("dotnet/macios" "dotnet/android" "dotnet/maui")

if $USE_WORKLOAD_SET_PACKAGE; then
    header "Step 3: Installing workloads via workload set package"

    info "Using workload set package: ${WORKLOAD_PKG_NAME} v${MATCHED_VERSION}"
    info "This package defines all manifest versions, so we only need the NuGet feeds"
    info "where the workload packs can be found."
    echo

    # Collect feeds from the repo builds on the channel (needed for workload packs).
    # For each build we collect feeds from two sources:
    #   1. The build's asset locations (from darc).
    #   2. The NuGet.config at the build's commit, filtered for darc-pub feeds
    #      referencing dotnet/macios, dotnet/android, or dotnet/maui.
    ALL_FEEDS=()
    for repo in "${REPOS[@]}"; do
        BUILD_JSON=$(darc get-latest-build --repo "$repo" --channel "$CHANNEL" --output-format json 2>/dev/null || echo "[]")
        BUILD_ID=$(echo "$BUILD_JSON" | jq -r '.[0].id // empty')
        if [[ -n "$BUILD_ID" ]]; then
            info "Collecting feeds from $repo (build $BUILD_ID) …"
            while IFS= read -r feed; do
                [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
            done < <(collect_feeds_from_build "$BUILD_ID")
            while IFS= read -r feed; do
                [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
            done < <(collect_feeds_from_nuget_config "$(echo "$BUILD_JSON" | jq '.[0]')")
        fi
    done

    # Also collect feeds from dotnet/dotnet build.
    if [[ -z "${DOTNET_BUILD_ID:-}" ]]; then
        DOTNET_BUILD_JSON=$(darc get-latest-build --repo dotnet/dotnet --channel "$CHANNEL" --output-format json 2>/dev/null)
        DOTNET_BUILD_ID=$(echo "$DOTNET_BUILD_JSON" | jq -r '.[0].id // empty')
    fi
    if [[ -n "${DOTNET_BUILD_ID:-}" ]]; then
        info "Collecting feeds from dotnet/dotnet (build $DOTNET_BUILD_ID) …"
        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$DOTNET_BUILD_ID")
    fi

    echo

    # De-duplicate feeds.
    UNIQUE_FEEDS=($(printf '%s\n' "${ALL_FEEDS[@]}" | sort -u))

    # Build --source args with well-known feeds and the workloads feed.
    WELL_KNOWN_FEEDS=(
        "$WORKLOADS_FEED"
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${DOTNET_MAJOR}/nuget/v3/index.json"
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${DOTNET_MAJOR}-transport/nuget/v3/index.json"
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json"
    )
    # Add transport feeds for the previous two major versions.
    for prev in $((DOTNET_MAJOR - 1)) $((DOTNET_MAJOR - 2)); do
        [[ $prev -ge 6 ]] && WELL_KNOWN_FEEDS+=(
            "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${prev}/nuget/v3/index.json"
            "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${prev}-transport/nuget/v3/index.json"
        )
    done

    SOURCE_ARGS=()
    for feed in "${UNIQUE_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done
    for feed in "${WELL_KNOWN_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done
    SOURCE_ARGS+=(--source "https://api.nuget.org/v3/index.json")

    # Convert NuGet package version back to SDK-style version for --version flag.
    # NuGet "11.100.0-preview.2.26153.1" → SDK workload version "11.0.100-preview.2.26153.1"
    # Formula: major.(second/1000).(second%1000) then append any pre-release suffix.
    NUGET_BASE=$(echo "$MATCHED_VERSION" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+')
    NUGET_SUFFIX=$(echo "$MATCHED_VERSION" | sed -n 's/^[0-9]*\.[0-9]*\.[0-9]*//p')
    NV_MAJOR=$(echo "$NUGET_BASE" | cut -d. -f1)
    NV_SECOND=$(echo "$NUGET_BASE" | cut -d. -f2)
    NV_MINOR=$((NV_SECOND / 1000))
    NV_PATCH=$((NV_SECOND % 1000))
    WORKLOAD_VERSION="${NV_MAJOR}.${NV_MINOR}.${NV_PATCH}${NUGET_SUFFIX}"

    info "Workload version: $WORKLOAD_VERSION"
    info "NuGet feed sources:"
    for feed in "${UNIQUE_FEEDS[@]}"; do
        echo "    $feed"
    done
    for feed in "${WELL_KNOWN_FEEDS[@]}"; do
        echo "    $feed (well-known)"
    done
    echo

    info "Running workload install …"
    INSTALL_CMD=("$DOTNET_CMD" workload install "${WORKLOADS[@]}"
        --version "$WORKLOAD_VERSION"
        "${SOURCE_ARGS[@]}"
        --include-previews)

    echo -e "${CYAN}  \$ ${INSTALL_CMD[*]}${NC}"
    if "${INSTALL_CMD[@]}"; then
        success "Workloads installed successfully!"
    else
        echo
        error "Workload install failed."
        echo
        warn "This can happen when the workload manifests reference packages from an"
        warn "unreleased servicing update (e.g., .NET $(( DOTNET_MAJOR - 1 )) runtime). In that case,"
        warn "you may need to wait for the next servicing release, or add additional"
        warn "NuGet sources manually."
        exit 1
    fi

else
    header "Step 3: Installing workloads via rollback file"

    info "No workload set package found on the dotnet-workloads feed."
    info "Constructing a rollback file from individual channel builds."
    echo

    # Get builds from each repo on the channel.
    BUILD_IDS=()
    BUILD_JSONS=()
    for i in "${!REPOS[@]}"; do
        repo="${REPOS[$i]}"
        BUILD_JSON=$(darc get-latest-build --repo "$repo" --channel "$CHANNEL" --output-format json 2>/dev/null || echo "[]")
        BUILD_ID=$(echo "$BUILD_JSON" | jq -r '.[0].id // empty')
        if [[ -n "$BUILD_ID" ]]; then
            success "Found $repo build $BUILD_ID on '$CHANNEL'"
            BUILD_IDS[$i]="$BUILD_ID"
            BUILD_JSONS[$i]=$(echo "$BUILD_JSON" | jq -c '.[0]')
        else
            die "No $repo build found on channel '$CHANNEL'. Cannot proceed."
        fi
    done
    echo

    # Ensure we have a dotnet/dotnet build ID for transport feeds and runtime manifests.
    if [[ -z "${DOTNET_BUILD_ID:-}" ]]; then
        info "Looking up dotnet/dotnet build on '$CHANNEL' …"
        DOTNET_BUILD_JSON=$(darc get-latest-build --repo dotnet/dotnet --channel "$CHANNEL" --output-format json 2>/dev/null)
        DOTNET_BUILD_ID=$(echo "$DOTNET_BUILD_JSON" | jq -r '.[0].id // empty')
        if [[ -n "$DOTNET_BUILD_ID" ]]; then
            success "Found dotnet/dotnet build $DOTNET_BUILD_ID"
        else
            warn "No dotnet/dotnet build found; runtime workload manifests will not be included."
        fi
    fi

    # Collect manifest versions and feeds from each repo build.
    info "Collecting manifest versions and NuGet feeds …"
    echo

    ROLLBACK_ENTRIES=""
    ALL_FEEDS=()

    for i in "${!REPOS[@]}"; do
        repo="${REPOS[$i]}"
        build_id="${BUILD_IDS[$i]}"
        info "$repo (build $build_id):"

        while IFS=' ' read -r manifest_name manifest_version; do
            [[ -z "$manifest_name" ]] && continue
            manifest_id=$(echo "$manifest_name" | sed -E 's/\.Manifest-[0-9]+\.[0-9]+\.[0-9]+$//')
            info "  $manifest_id → $manifest_version/$SDK_BAND"
            ROLLBACK_ENTRIES+="  \"$manifest_id\": \"$manifest_version/$SDK_BAND\","$'\n'
        done < <(collect_manifests_from_build "$build_id")

        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$build_id")

        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_nuget_config "${BUILD_JSONS[$i]}")

        echo
    done

    # Include runtime/mono/emscripten manifests from the dotnet/dotnet build.
    if [[ -n "${DOTNET_BUILD_ID:-}" ]]; then
        info "dotnet/dotnet (build $DOTNET_BUILD_ID):"
        while IFS=' ' read -r manifest_name manifest_version; do
            [[ -z "$manifest_name" ]] && continue
            manifest_id=$(echo "$manifest_name" | sed -E 's/\.Manifest-[0-9]+\.[0-9]+\.[0-9]+$//')
            # Only include emscripten/mono workloads (macios/android/maui already covered).
            if echo "$manifest_id" | grep -qiE 'Emscripten|Mono\.ToolChain'; then
                info "  $manifest_id → $manifest_version/$SDK_BAND"
                ROLLBACK_ENTRIES+="  \"$manifest_id\": \"$manifest_version/$SDK_BAND\","$'\n'
            fi
        done < <(collect_manifests_from_build "$DOTNET_BUILD_ID")

        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$DOTNET_BUILD_ID")
        echo
    fi

    # De-duplicate feeds.
    UNIQUE_FEEDS=($(printf '%s\n' "${ALL_FEEDS[@]}" | sort -u))

    # Remove trailing comma from the last entry.
    ROLLBACK_ENTRIES=$(printf '%s' "$ROLLBACK_ENTRIES" | sed '$ s/,$//')

    # Write the rollback file (workload set JSON).
    ROLLBACK_FILE="$SCRIPT_DIR/workload-rollback.json"
    printf '{\n%s\n}\n' "$ROLLBACK_ENTRIES" > "$ROLLBACK_FILE"

    success "Created rollback file: $ROLLBACK_FILE"
    info "Contents:"
    cat "$ROLLBACK_FILE" | sed 's/^/    /'
    echo

    # Install the custom workload set into the SDK directory.
    # Note: --from-rollback-file was removed in .NET 9+. We manually place the
    # workload set JSON in the SDK's sdk-manifests directory instead.
    if [[ -n "$DOTNET_DIR" ]]; then
        SDK_ROOT="$DOTNET_DIR"
    else
        SDK_ROOT=$("$DOTNET_CMD" --info 2>/dev/null | grep 'Base Path' | sed -E 's/.*Base Path:[[:space:]]*//' | sed -E 's|/sdk/[^/]+/$||')
        if [[ -z "$SDK_ROOT" ]]; then
            SDK_ROOT=$(dirname "$(dirname "$(command -v dotnet)")")
        fi
    fi

    WORKLOAD_SET_VERSION="99.99.99-custom"
    WORKLOAD_SET_DIR="$SDK_ROOT/sdk-manifests/$SDK_BAND/workloadsets/$WORKLOAD_SET_VERSION"
    info "Installing custom workload set to: $WORKLOAD_SET_DIR"
    mkdir -p "$WORKLOAD_SET_DIR"
    cp "$ROLLBACK_FILE" "$WORKLOAD_SET_DIR/microsoft.net.workloads.workloadset.json"
    success "Custom workload set installed."
    echo

    # Build the install command with well-known feeds.
    WELL_KNOWN_FEEDS=(
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${DOTNET_MAJOR}/nuget/v3/index.json"
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${DOTNET_MAJOR}-transport/nuget/v3/index.json"
        "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json"
    )
    for prev in $((DOTNET_MAJOR - 1)) $((DOTNET_MAJOR - 2)); do
        [[ $prev -ge 6 ]] && WELL_KNOWN_FEEDS+=(
            "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${prev}/nuget/v3/index.json"
            "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${prev}-transport/nuget/v3/index.json"
        )
    done

    SOURCE_ARGS=()
    for feed in "${UNIQUE_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done
    for feed in "${WELL_KNOWN_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done
    SOURCE_ARGS+=(--source "https://api.nuget.org/v3/index.json")

    info "NuGet feed sources:"
    for feed in "${UNIQUE_FEEDS[@]}"; do
        echo "    $feed"
    done
    for feed in "${WELL_KNOWN_FEEDS[@]}"; do
        echo "    $feed (well-known)"
    done
    echo

    info "Running workload install …"
    INSTALL_CMD=("$DOTNET_CMD" workload install "${WORKLOADS[@]}"
        --skip-manifest-update
        "${SOURCE_ARGS[@]}"
        --include-previews)

    echo -e "${CYAN}  \$ ${INSTALL_CMD[*]}${NC}"
    if "${INSTALL_CMD[@]}"; then
        success "Workloads installed successfully!"
    else
        echo
        error "Workload install failed."
        echo
        warn "This can happen when the workload manifests reference packages from an"
        warn "unreleased servicing update (e.g., .NET $(( DOTNET_MAJOR - 1 )) runtime). In that case,"
        warn "you may need to wait for the next servicing release, or add additional"
        warn "NuGet sources manually."
        warn ""
        warn "The rollback file was written to: $ROLLBACK_FILE"
        warn "You can re-run the install command manually with additional sources."
        exit 1
    fi
fi

# ── Done ───────────────────────────────────────────────────────────────────────

header "Summary"

info "Installed workloads: ${WORKLOADS[*]}"
echo

"$DOTNET_CMD" workload list
echo

success "Done!"

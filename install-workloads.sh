#!/bin/bash
set -euo pipefail

#
# install-workloads.sh
#
# Installs unpublished .NET workloads (iOS, Android, MAUI, etc.) from a darc channel.
#
# This script:
#   1. Optionally downloads a specific (possibly unpublished) .NET SDK from the channel.
#   2. Checks if a ".NET X Workload Release" channel has builds for all repos.
#   3. If yes: installs workloads using 'dotnet workload install --version ... --source ...'
#   4. If no:  constructs a rollback file from individual repo builds and installs with that.
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTNET_DIR=""
CHANNEL=""
DOWNLOAD_DOTNET=false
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
  --download-dotnet     Download the .NET SDK from the channel instead of using
                        the current one.
  --dotnet-dir <dir>    Directory for the downloaded SDK (default: .dotnet).
  --workloads <list>    Comma-separated list of workloads to install
                        (default: maui,ios,android,maccatalyst,macos,tvos).
  --verbose             Show detailed darc/dotnet output.
  -h, --help            Show this help message.

Examples:
  # Use current .NET, install workloads from ".NET 10":
  $(basename "$0") --channel ".NET 10"

  # Download .NET and install workloads:
  $(basename "$0") --channel ".NET 10" --download-dotnet

  # Install only ios and maui:
  $(basename "$0") --channel ".NET 10" --workloads ios,maui
EOF
    exit 0
}

# ── Argument parsing ───────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --channel)      CHANNEL="$2"; shift 2 ;;
        --download-dotnet) DOWNLOAD_DOTNET=true; shift ;;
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
    # The SDK version is in the asset name pattern: Sdk/<full-version>/dotnet-sdk-<public-version>-…
    # We look for a tar.gz asset to find both the public and full SDK versions.
    SDK_ASSET_JSON=$(darc get-asset --build "$DOTNET_BUILD_ID" --output-format json 2>/dev/null \
        | jq '[.[] | select(.name | test("dotnet-sdk-.*\\.tar\\.gz$")) | select(.name | test("sha512") | not)]')

    SDK_PUBLIC_VERSION=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].version')
    SDK_FULL_NAME=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].name')
    [[ "$SDK_PUBLIC_VERSION" != "null" && -n "$SDK_PUBLIC_VERSION" ]] \
        || die "Could not find SDK version from build $DOTNET_BUILD_ID."

    # Extract the full internal SDK version from the asset path (e.g. "10.0.106-servicing.26152.119")
    SDK_INTERNAL_VERSION=$(echo "$SDK_FULL_NAME" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+-[a-z]+\.[0-9]+\.[0-9]+' | head -1)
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

    info "Downloading $TARBALL_NAME …"
    info "URL: $DOWNLOAD_URL"

    mkdir -p "$DOTNET_DIR"
    TARBALL_PATH="$DOTNET_DIR/$TARBALL_NAME"

    if ! curl -fSL --retry 3 -o "$TARBALL_PATH" "$DOWNLOAD_URL"; then
        warn "Direct download failed; trying dotnet-install.sh …"
        # Fallback: use dotnet-install.sh with a custom feed
        INSTALL_SCRIPT="$DOTNET_DIR/dotnet-install.sh"
        curl -fSL -o "$INSTALL_SCRIPT" https://dot.net/v1/dotnet-install.sh
        chmod +x "$INSTALL_SCRIPT"
        run "$INSTALL_SCRIPT" --version "$SDK_INTERNAL_VERSION" --install-dir "$DOTNET_DIR" \
            --azure-feed "$CI_FEED" --no-path
    else
        success "Downloaded $TARBALL_NAME"
        info "Extracting to $DOTNET_DIR …"
        tar -xzf "$TARBALL_PATH" -C "$DOTNET_DIR"
        rm -f "$TARBALL_PATH"
        success "Extracted SDK to $DOTNET_DIR"
    fi

    DOTNET_CMD="$DOTNET_DIR/dotnet"
    [[ -x "$DOTNET_CMD" ]] || die "dotnet binary not found at $DOTNET_CMD after extraction."

    # Determine the SDK band (e.g. "10.0.100") from the SDK version.
    SDK_BAND=$(echo "$SDK_PUBLIC_VERSION" | sed -E 's/([0-9]+\.[0-9]+\.)[0-9]{1}[0-9]{2}/\100/')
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
    SDK_BAND=$(echo "$SDK_VERSION" | sed -E 's/([0-9]+\.[0-9]+\.)[0-9]{1}[0-9]{2}/\100/')
    info "SDK version: $SDK_VERSION"
    info "SDK band:    $SDK_BAND"
    echo
fi

# ── Step 2: Check for ".NET X Workload Release" channel ───────────────────────

header "Step 2: Checking for Workload Release channel"

WORKLOAD_RELEASE_CHANNEL=".NET $DOTNET_MAJOR Workload Release"
info "Looking for builds on channel '$WORKLOAD_RELEASE_CHANNEL' …"

# We check for builds from all three repos: macios, android, maui.
REPOS=("dotnet/macios" "dotnet/android" "dotnet/maui")
declare -A RELEASE_BUILD_IDS

ALL_FOUND=true
for repo in "${REPOS[@]}"; do
    BUILD_JSON=$(darc get-latest-build --repo "$repo" --channel "$WORKLOAD_RELEASE_CHANNEL" --output-format json 2>/dev/null || echo "[]")
    BUILD_ID=$(echo "$BUILD_JSON" | jq -r '.[0].id // empty')
    if [[ -n "$BUILD_ID" ]]; then
        success "Found $repo build $BUILD_ID on '$WORKLOAD_RELEASE_CHANNEL'"
        RELEASE_BUILD_IDS[$repo]="$BUILD_ID"
    else
        warn "No $repo build found on '$WORKLOAD_RELEASE_CHANNEL'"
        ALL_FOUND=false
    fi
done

echo

# ── Step 3: Install workloads ─────────────────────────────────────────────────

if $ALL_FOUND; then
    header "Step 3: Installing workloads via Workload Release channel"

    info "All repos have builds on the Workload Release channel."
    info "Collecting NuGet feed sources from each build …"

    # Collect all feeds from the release builds.
    ALL_FEEDS=()
    for repo in "${REPOS[@]}"; do
        build_id="${RELEASE_BUILD_IDS[$repo]}"
        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$build_id")
    done

    # Also check dotnet/dotnet build for feeds (transport feeds).
    if $DOWNLOAD_DOTNET && [[ -n "${DOTNET_BUILD_ID:-}" ]]; then
        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$DOTNET_BUILD_ID")
    fi

    # De-duplicate feeds.
    UNIQUE_FEEDS=($(printf '%s\n' "${ALL_FEEDS[@]}" | sort -u))

    info "Found ${#UNIQUE_FEEDS[@]} NuGet feed source(s):"
    for feed in "${UNIQUE_FEEDS[@]}"; do
        echo "    $feed"
    done
    echo

    # Build the install command.
    SOURCE_ARGS=()
    for feed in "${UNIQUE_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done

    # Add the default NuGet.org source.
    SOURCE_ARGS+=(--source "https://api.nuget.org/v3/index.json")

    # Determine the workload version.
    # The workload version to install comes from the dotnet/dotnet build.
    # If we downloaded .NET, we already know it. Otherwise query for it.
    if [[ -z "${SDK_PUBLIC_VERSION:-}" ]]; then
        info "Looking up dotnet/dotnet build to determine workload version …"
        DOTNET_BUILD_JSON=$(darc get-latest-build --repo dotnet/dotnet --channel "$CHANNEL" --output-format json 2>/dev/null)
        DOTNET_BUILD_ID=$(echo "$DOTNET_BUILD_JSON" | jq -r '.[0].id')
        SDK_ASSET_JSON=$(darc get-asset --build "$DOTNET_BUILD_ID" --output-format json 2>/dev/null \
            | jq '[.[] | select(.name | test("dotnet-sdk-.*\\.tar\\.gz$")) | select(.name | test("sha512") | not)]')
        SDK_PUBLIC_VERSION=$(echo "$SDK_ASSET_JSON" | jq -r '.[0].version')
    fi

    WORKLOAD_VERSION="$SDK_PUBLIC_VERSION"
    info "Workload version: $WORKLOAD_VERSION"
    echo

    info "Running workload install …"
    INSTALL_CMD=("$DOTNET_CMD" workload install "${WORKLOADS[@]}"
        --version "$WORKLOAD_VERSION"
        "${SOURCE_ARGS[@]}"
        --skip-manifest-update
        --include-previews)

    echo -e "${CYAN}  \$ ${INSTALL_CMD[*]}${NC}"
    "${INSTALL_CMD[@]}" && success "Workloads installed successfully!" || die "Workload install failed."

else
    header "Step 3: Installing workloads via rollback file"

    info "Not all repos have builds on '$WORKLOAD_RELEASE_CHANNEL'."
    info "Falling back to constructing a workload set from individual channel builds."
    echo

    # Get builds from each repo on the original channel.
    declare -A CHANNEL_BUILD_IDS
    for repo in "${REPOS[@]}"; do
        BUILD_JSON=$(darc get-latest-build --repo "$repo" --channel "$CHANNEL" --output-format json 2>/dev/null || echo "[]")
        BUILD_ID=$(echo "$BUILD_JSON" | jq -r '.[0].id // empty')
        if [[ -n "$BUILD_ID" ]]; then
            success "Found $repo build $BUILD_ID on '$CHANNEL'"
            CHANNEL_BUILD_IDS[$repo]="$BUILD_ID"
        else
            die "No $repo build found on channel '$CHANNEL'. Cannot proceed."
        fi
    done

    echo

    # Collect manifest entries and feeds from each build.
    info "Collecting manifest versions and NuGet feeds from each build …"
    echo

    ROLLBACK_ENTRIES=""
    ALL_FEEDS=()

    for repo in "${REPOS[@]}"; do
        build_id="${CHANNEL_BUILD_IDS[$repo]}"
        info "$repo (build $build_id):"

        # Collect manifests.
        while IFS=' ' read -r manifest_name manifest_version; do
            [[ -z "$manifest_name" ]] && continue
            # The manifest ID is derived from the asset name:
            #   Microsoft.NET.Sdk.iOS.Manifest-10.0.100 → Microsoft.NET.Sdk.iOS
            manifest_id=$(echo "$manifest_name" | sed -E 's/\.Manifest-[0-9]+\.[0-9]+\.[0-9]+$//')
            info "  $manifest_id → $manifest_version/$SDK_BAND"
            ROLLBACK_ENTRIES+="  \"$manifest_id\": \"$manifest_version/$SDK_BAND\","$'\n'
        done < <(collect_manifests_from_build "$build_id")

        # Collect feeds.
        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$build_id")

        echo
    done

    # Also collect feeds and manifests from dotnet/dotnet (for runtime workloads).
    if [[ -n "${DOTNET_BUILD_ID:-}" ]]; then
        info "dotnet/dotnet (build $DOTNET_BUILD_ID):"
        while IFS=' ' read -r manifest_name manifest_version; do
            [[ -z "$manifest_name" ]] && continue
            manifest_id=$(echo "$manifest_name" | sed -E 's/\.Manifest-[0-9]+\.[0-9]+\.[0-9]+$//')
            # Only include emscripten/mono workloads (avoid duplicating macios/android/maui).
            if echo "$manifest_id" | grep -qiE 'Emscripten|Mono\.ToolChain'; then
                info "  $manifest_id → $manifest_version/$SDK_BAND"
                ROLLBACK_ENTRIES+="  \"$manifest_id\": \"$manifest_version/$SDK_BAND\","$'\n'
            fi
        done < <(collect_manifests_from_build "$DOTNET_BUILD_ID")

        while IFS= read -r feed; do
            [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
        done < <(collect_feeds_from_build "$DOTNET_BUILD_ID")
        echo
    else
        # If we didn't download .NET, still query dotnet/dotnet for transport manifests.
        info "Looking up dotnet/dotnet build for runtime workload manifests …"
        DOTNET_BUILD_JSON=$(darc get-latest-build --repo dotnet/dotnet --channel "$CHANNEL" --output-format json 2>/dev/null)
        DOTNET_BUILD_ID=$(echo "$DOTNET_BUILD_JSON" | jq -r '.[0].id // empty')
        if [[ -n "$DOTNET_BUILD_ID" ]]; then
            while IFS=' ' read -r manifest_name manifest_version; do
                [[ -z "$manifest_name" ]] && continue
                manifest_id=$(echo "$manifest_name" | sed -E 's/\.Manifest-[0-9]+\.[0-9]+\.[0-9]+$//')
                if echo "$manifest_id" | grep -qiE 'Emscripten|Mono\.ToolChain'; then
                    info "  $manifest_id → $manifest_version/$SDK_BAND"
                    ROLLBACK_ENTRIES+="  \"$manifest_id\": \"$manifest_version/$SDK_BAND\","$'\n'
                fi
            done < <(collect_manifests_from_build "$DOTNET_BUILD_ID")

            while IFS= read -r feed; do
                [[ -n "$feed" ]] && ALL_FEEDS+=("$feed")
            done < <(collect_feeds_from_build "$DOTNET_BUILD_ID")
        fi
        echo
    fi

    # De-duplicate feeds.
    UNIQUE_FEEDS=($(printf '%s\n' "${ALL_FEEDS[@]}" | sort -u))

    # Remove trailing comma from the last entry.
    ROLLBACK_ENTRIES=$(echo "$ROLLBACK_ENTRIES" | sed '$ s/,$//')

    # Write the rollback file (workload set JSON).
    ROLLBACK_FILE="$SCRIPT_DIR/workload-rollback.json"
    cat > "$ROLLBACK_FILE" <<EOF
{
$ROLLBACK_ENTRIES
}
EOF

    success "Created rollback file: $ROLLBACK_FILE"
    info "Contents:"
    cat "$ROLLBACK_FILE" | sed 's/^/    /'
    echo

    # Install the custom workload set into the SDK directory.
    # We need to place the workload set JSON where the SDK can find it.
    if [[ -n "$DOTNET_DIR" ]]; then
        SDK_ROOT="$DOTNET_DIR"
    else
        SDK_ROOT=$(dirname "$(dirname "$(command -v dotnet)")")
    fi

    WORKLOAD_SET_DIR="$SDK_ROOT/sdk-manifests/$SDK_BAND/workloadsets/custom-rollback"
    info "Installing custom workload set to: $WORKLOAD_SET_DIR"
    mkdir -p "$WORKLOAD_SET_DIR"
    cp "$ROLLBACK_FILE" "$WORKLOAD_SET_DIR/microsoft.net.workloads.workloadset.json"
    success "Custom workload set installed."
    echo

    # Build the install command.
    SOURCE_ARGS=()
    for feed in "${UNIQUE_FEEDS[@]}"; do
        SOURCE_ARGS+=(--source "$feed")
    done
    SOURCE_ARGS+=(--source "https://api.nuget.org/v3/index.json")

    info "Found ${#UNIQUE_FEEDS[@]} NuGet feed source(s):"
    for feed in "${UNIQUE_FEEDS[@]}"; do
        echo "    $feed"
    done
    echo

    info "Running workload install with --skip-manifest-update …"
    INSTALL_CMD=("$DOTNET_CMD" workload install "${WORKLOADS[@]}"
        --skip-manifest-update
        "${SOURCE_ARGS[@]}"
        --include-previews)

    echo -e "${CYAN}  \$ ${INSTALL_CMD[*]}${NC}"
    "${INSTALL_CMD[@]}" && success "Workloads installed successfully!" || die "Workload install failed."
fi

# ── Done ───────────────────────────────────────────────────────────────────────

header "Summary"

info "Installed workloads: ${WORKLOADS[*]}"
echo

"$DOTNET_CMD" workload list
echo

success "Done!"

# install-workloads.sh

A bash script that installs unpublished .NET workloads (iOS, Android, MAUI, etc.) from a [darc](https://github.com/dotnet/arcade/blob/main/Documentation/Darc.md) channel.

## How it works

1. **Download .NET SDK** (optional): Finds the latest `dotnet/dotnet` build on the specified darc channel, downloads the SDK tarball, and extracts it locally. The tarball is cached for reuse across runs.

2. **Check for workload set package**: Queries the [dotnet-workloads](https://dev.azure.com/dnceng/public/_packaging?_a=feed&feed=dotnet-workloads) NuGet feed for a `Microsoft.NET.Workloads.<sdk-band>` package (e.g. `Microsoft.NET.Workloads.11.0.100-preview.2`). If found, it uses the latest available version.

3. **Install workloads**:
   - **Workload set package path**: If the package exists, runs `dotnet workload install --version <version> --source <feeds>`.
   - **Rollback file path**: If not, constructs a workload set JSON from individual `dotnet/macios`, `dotnet/android`, and `dotnet/maui` builds on the channel, and installs it into the SDK directory.

NuGet feed sources are collected from build asset locations and from each repo's `NuGet.config` at the build commit (to pick up `darc-pub-*` feeds with unpublished packages).

## Prerequisites

- **darc**: `dotnet tool install --global Microsoft.DotNet.Darc`
- **jq**: `brew install jq` (macOS) or `apt-get install jq` (Linux)
- **dotnet**: Required if not using `--download-dotnet`
- **curl**: For downloading SDK tarballs and querying NuGet feeds

## Usage

```
install-workloads.sh --channel <channel> [options]
```

### Required

| Flag | Description |
|------|-------------|
| `--channel <name>` | The darc channel (e.g. `".NET 10"`, `".NET 11.0.1xx SDK Preview 2"`) |

### Options

| Flag | Description |
|------|-------------|
| `--download-dotnet` | Download the .NET SDK from the channel instead of using the system one |
| `--dotnet-dir <dir>` | Directory for the downloaded SDK (default: `.dotnet` in the script directory) |
| `--workloads <list>` | Comma-separated workloads to install (default: `maui,ios,android,maccatalyst,macos,tvos`) |
| `--verbose` | Show detailed output |
| `-h`, `--help` | Show help |

## Examples

```bash
# Download .NET 11 preview SDK and install iOS workload:
./install-workloads.sh --channel ".NET 11.0.1xx SDK Preview 2" --download-dotnet --workloads ios

# Use current .NET, install all default workloads from .NET 10:
./install-workloads.sh --channel ".NET 10"

# Download .NET and install iOS + MAUI:
./install-workloads.sh --channel ".NET 10" --download-dotnet --workloads ios,maui
```

## Notes

- The downloaded SDK tarball is cached in the script directory (e.g. `dotnet-sdk-11.0.100-preview.2.26122.107-osx-arm64.tar.gz`) and reused on subsequent runs.
- When using `--download-dotnet`, the SDK is extracted into a local `.dotnet` directory to avoid affecting the system-wide installation.
- The script handles both stable SDK versions (e.g. `10.0.106`) and preview/RC versions (e.g. `11.0.100-preview.2.26122.107`).

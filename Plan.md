# Install unpublished build of dotnet + workloads.

I want a bash script that installs unpublished workloads.

Input:

* A darc channel (`darc get-channels`).
* Whether to download .NET, or use the current one.

Output:

* If downloading .NET, get the .NET version using:
	* `darc get-latest-build --repo dotnet/dotnet --channel ...` (to get the bar build id)
	* `darc get-asset --id ...` (to get the .NET version + nuget feed to find those version)
	* Download a tar.gz of this version of .NET (using the dotnet-install.sh script) and install it into .dotnet.
  * Cache this tar.gz file in the local directory, and re-use it instead of re-downloading it if it's already there.

* Check if the 'dotnet-workloads' feed has a workload set package for the desired .NET version.
  * Feed: https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-workloads/nuget/v3/index.json
  * Example package names; figure out the actual package name from the .NET version.
    * Microsoft.NET.Workloads.10.0.100
    * Microsoft.NET.Workloads.10.0.200
    * Microsoft.NET.Workloads.11.0.100-preview.2
  * If there's a workload set package, use it to construct a 'dotnet workload install <workloads> --version X.Y.Z --source src1 --source src2 ...' command to install the workload. The 'X.Y.Z' version is the last version available for the package found in the dotnet-workloads feed.

* When collecting NuGet feed sources for the install command, also look at the NuGet.config from the commit for each repo build (dotnet/macios, dotnet/android, dotnet/maui), and include any darc-pub feeds for any of the three repos (e.g. darc-pub-dotnet-macios-*, darc-pub-dotnet-android-*, darc-pub-dotnet-maui-*). These feeds contain unpublished packages that the workload manifests reference.

* Otherwise get the latest builds for the dotnet/android, dotnet/macios and dotnet/maui repositories for the specified channel, and use those to construct a workload rollback file that can be passed to 'dotnet workload install <workloads> --from-rollback-file <rollback.json> ...'

Notes:

* Always choose public feeds when possible
* The script should explain what it does in detail.
* Write the bash script in the current directory.
* Commit changes incrementally, explaining current work + any problems and findings in each commit message.

Testing:

* Make sure the script works, but only using a downloaded tar.gz version of .NET, to avoid messing up the machine-wide .NET installation.
* Verify the script using 'shellcheck'.

Testing results (2026-03-04):

* The script successfully:
  * Downloads the .NET SDK from the dotnet/dotnet build on the channel.
  * Discovers builds on the ".NET 10 Workload Release" channel.
  * Collects manifest versions and NuGet feeds from all builds.
  * Creates a workload set JSON and installs it into the SDK directory.
  * Constructs the correct `dotnet workload install` command with all sources.
* The `dotnet workload install` command currently fails because the workload
  manifests reference .NET 9 runtime packages version 9.0.16 which hasn't been
  released yet (latest on NuGet: 9.0.13, latest on ".NET 9" darc channel: 9.0.15).
  This is a timing issue — the install will work once the .NET 9 March servicing
  release ships.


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

* Check if the ".NET X Workload Release" channel has builds already, if so use those to construct a 'dotnet workload install <workloads> --version X.Y.Z --source src1 --source src2 ...' command to install the workload.
* Otherwise get the latest builds for the dotnet/android, dotnet/macios and dotnet/maui repositories for the specified channel, and use those to construct a workload rollback file that can be passed to 'dotnet workload install <workloads> ...'

Notes:

* Always choose public feeds when possible
* The script should explain what it does in detail.
* Write the bash script in the current directory.
* Commit changes incrementally, explaining current work + any problems and findings in each commit message.

Testing:

* Make sure the script works, but only using a downloaded tar.gz version of .NET, to avoid messing up the machine-wide .NET installation.

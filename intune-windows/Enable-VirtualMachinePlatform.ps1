# Enables Windows Virtual Machine Platform required by Claude Cowork.
# Intune: run as 64-bit PowerShell in system context.
# A restart may be required before Cowork can use the feature.

$ErrorActionPreference = 'Stop'

$featureName = 'VirtualMachinePlatform'
$feature = Get-WindowsOptionalFeature -Online -FeatureName $featureName

if ($feature.State -eq 'Enabled') {
    Write-Output "$featureName is already enabled."
    exit 0
}

$result = Enable-WindowsOptionalFeature -Online -FeatureName $featureName -All -NoRestart
Write-Output "$featureName enable requested. RestartNeeded=$($result.RestartNeeded)"

if ($result.RestartNeeded -eq $true) {
    exit 3010
}

exit 0

# Detects whether Windows Virtual Machine Platform is enabled.
# Intune/Remediations: exit 0 = detected/compliant, exit 1 = not detected.

try {
    $feature = Get-WindowsOptionalFeature -Online -FeatureName 'VirtualMachinePlatform' -ErrorAction Stop
    if ($feature.State -eq 'Enabled') {
        Write-Output 'VirtualMachinePlatform is enabled.'
        exit 0
    }

    Write-Output "VirtualMachinePlatform is $($feature.State)."
    exit 1
}
catch {
    Write-Output "Could not detect VirtualMachinePlatform: $($_.Exception.Message)"
    exit 1
}

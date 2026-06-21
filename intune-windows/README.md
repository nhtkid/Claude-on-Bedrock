# Claude Desktop Windows Intune Deployment

Inputs:

- MSIX package: `<path-to-Claude.msix>`
- Package identity: `Claude`
- Version: `1.12603.1.0`
- Architecture: `x64`
- Publisher display name: `Anthropic, PBC`

## Intune Objects

Recommended objects:

1. Windows line-of-business app for `Claude.msix`.
2. PowerShell script: `Apply-Claude-Bedrock-Policy.ps1`.
3. PowerShell script: `Enable-VirtualMachinePlatform.ps1`.

Optional detection/remediation helpers:

- `Detect-Claude-Bedrock-Policy.ps1`
- `Detect-VirtualMachinePlatform.ps1`

## Assignment

Assign all three required objects to the same Windows target group.

Order matters operationally:

1. Enable Virtual Machine Platform.
2. Apply Claude managed policy.
3. Install Claude Desktop MSIX.

In practice, Intune may deliver these in parallel. Claude reads the managed policy at launch, and Virtual Machine Platform may require a reboot before Cowork is fully functional.

## Notes

- Claude's Windows Cowork requirement is `Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart`.
- Claude's silent enterprise deployment path uses the MSIX directly through Intune or another management tool.
- Microsoft Intune LOB app deployment for MSIX requires the package to be signed and trusted by target Windows devices.
- `Apply-Claude-Bedrock-Policy.ps1` also deploys `managedMcpServers` for the built-in Microsoft 365 local connector using client ID `00000000-0000-4000-8000-000000000201`.

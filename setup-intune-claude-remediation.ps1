$ErrorActionPreference = "Stop"

$tenantId = "00000000-0000-4000-8000-000000000000"
$windowsGroupId = "00000000-0000-4000-8000-000000000101"
$displayName = "Claude Desktop - Bedrock Managed Policy Remediation"

Connect-MgGraph -TenantId $tenantId -Scopes @(
  "DeviceManagementScripts.ReadWrite.All",
  "DeviceManagementConfiguration.ReadWrite.All",
  "Device.Read.All",
  "Group.ReadWrite.All"
) -NoWelcome -ContextScope CurrentUser | Out-Null

function Invoke-GraphJson {
  param(
    [Parameter(Mandatory = $true)][string]$Method,
    [Parameter(Mandatory = $true)][string]$Uri,
    $Body = $null
  )

  if ($null -eq $Body) {
    return Invoke-MgGraphRequest -Method $Method -Uri $Uri
  }

  $json = $Body | ConvertTo-Json -Depth 30
  return Invoke-MgGraphRequest -Method $Method -Uri $Uri -Body $json -ContentType "application/json"
}

function Get-DeviceHealthScriptByName {
  param([string]$Name)

  $res = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts"
  return @($res.value | Where-Object displayName -eq $Name | Sort-Object createdDateTime)[0]
}

$remediatePath = Join-Path $PSScriptRoot "intune-windows/Apply-Claude-Bedrock-Policy.ps1"

# Intune currently normalizes runRemediationScript to false for this tenant's
# assignment, so the hourly detection phase must be self-healing.
$detectBytes = [System.IO.File]::ReadAllBytes($remediatePath)
$remediateBytes = [System.IO.File]::ReadAllBytes($remediatePath)

$body = @{
  "@odata.type"                = "#microsoft.graph.deviceHealthScript"
  displayName                  = $displayName
  description                  = "Detects and applies Claude Desktop managed policy keys for Amazon Bedrock."
  publisher                    = "Example Corp"
  roleScopeTagIds              = @("0")
  runAsAccount                 = "system"
  runAs32Bit                   = $false
  enforceSignatureCheck        = $false
  detectionScriptContent       = [Convert]::ToBase64String($detectBytes)
  remediationScriptContent     = [Convert]::ToBase64String($remediateBytes)
  detectionScriptParameters    = @()
  remediationScriptParameters  = @()
}

$existing = Get-DeviceHealthScriptByName -Name $displayName
if ($existing) {
  Invoke-GraphJson -Method DELETE -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts/$($existing.id)" | Out-Null
  Start-Sleep -Seconds 3
  $action = "existing/recreated"
} else {
  $action = "created"
}

$body.version = "1.0"
$body.isGlobalScript = $false
$script = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts" -Body $body

$assignBody = @{
  deviceHealthScriptAssignments = @(
    @{
      "@odata.type"        = "#microsoft.graph.deviceHealthScriptAssignment"
      runRemediationScript = $true
      runSchedule          = @{
        "@odata.type" = "#microsoft.graph.deviceHealthScriptHourlySchedule"
        interval      = 1
      }
      target               = @{
        "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
        groupId       = $windowsGroupId
      }
    }
  )
}

Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts/$($script.id)/assign" -Body $assignBody | Out-Null

$verified = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts/$($script.id)?`$expand=assignments"

[pscustomobject]@{
  action      = $action
  id          = $verified.id
  displayName = $verified.displayName
  runAsAccount = $verified.runAsAccount
  runAs32Bit = $verified.runAs32Bit
  assignments = $verified.assignments
} | ConvertTo-Json -Depth 20

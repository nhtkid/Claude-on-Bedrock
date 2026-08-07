$ErrorActionPreference = "Stop"

$tenantId = "00000000-0000-4000-8000-000000000000"
$windowsGroupId = "00000000-0000-4000-8000-000000000101"
$windowsGroupName = "Intune-BYOD-Windows"

Connect-MgGraph -TenantId $tenantId -Scopes @(
  "DeviceManagementConfiguration.ReadWrite.All",
  "DeviceManagementManagedDevices.ReadWrite.All",
  "Group.ReadWrite.All",
  "User.Read.All",
  "Device.Read.All"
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

function Get-PolicyByName {
  param(
    [Parameter(Mandatory = $true)][string]$Uri,
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$ODataType = $null
  )

  $res = Invoke-GraphJson -Method GET -Uri $Uri
  $items = @($res.value | Where-Object displayName -eq $Name)
  if ($ODataType) {
    $items = @($items | Where-Object { $_.'@odata.type' -eq $ODataType })
  }
  return @($items | Sort-Object createdDateTime)[0]
}

function Assign-CompliancePolicy {
  param([string]$PolicyId)

  $body = @{
    assignments = @(
      @{
        "@odata.type" = "#microsoft.graph.deviceCompliancePolicyAssignment"
        target        = @{
          "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
          groupId       = $windowsGroupId
        }
      }
    )
  }
  Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceManagement/deviceCompliancePolicies/$PolicyId/assign" -Body $body | Out-Null
}

function Assign-DeviceConfiguration {
  param([string]$PolicyId)

  $body = @{
    assignments = @(
      @{
        "@odata.type" = "#microsoft.graph.deviceConfigurationAssignment"
        target        = @{
          "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
          groupId       = $windowsGroupId
        }
      }
    )
  }
  Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceManagement/deviceConfigurations/$PolicyId/assign" -Body $body | Out-Null
}

function Ensure-WindowsCompliancePolicy {
  $name = "Windows BYOD - Minimum Compliance"
  $uri = "https://graph.microsoft.com/v1.0/deviceManagement/deviceCompliancePolicies"
  $existing = Get-PolicyByName -Uri $uri -Name $name -ODataType "#microsoft.graph.windows10CompliancePolicy"

  $body = @{
    "@odata.type"                         = "#microsoft.graph.windows10CompliancePolicy"
    displayName                           = $name
    description                           = "Minimum BYOD compliance for personal Windows devices enrolled in Intune."
    roleScopeTagIds                       = @("0")
    passwordRequired                      = $false
    osMinimumVersion                      = "10.0.19045.0"
    storageRequireEncryption              = $true
    activeFirewallRequired                = $true
    defenderEnabled                       = $true
    antivirusRequired                     = $true
    antiSpywareRequired                   = $true
    rtpEnabled                            = $true
  }

  if ($existing) {
    Invoke-GraphJson -Method PATCH -Uri "$uri/$($existing.id)" -Body $body | Out-Null
    $policy = Invoke-GraphJson -Method GET -Uri "$uri/$($existing.id)"
    $action = "existing/updated"
  } else {
    $body.scheduledActionsForRule = @(
      @{
        "@odata.type" = "#microsoft.graph.deviceComplianceScheduledActionForRule"
        ruleName      = "PasswordRequired"
        scheduledActionConfigurations = @(
          @{
            "@odata.type"          = "#microsoft.graph.deviceComplianceActionItem"
            actionType             = "block"
            gracePeriodHours       = 72
            notificationTemplateId = ""
          }
        )
      }
    )
    $policy = Invoke-GraphJson -Method POST -Uri $uri -Body $body
    $action = "created"
  }

  # Some newer Windows compliance flags are only persisted reliably through beta.
  $betaPatch = @{
    "@odata.type"             = "#microsoft.graph.windows10CompliancePolicy"
    osMinimumVersion          = "10.0.19045.0"
    storageRequireEncryption  = $true
    activeFirewallRequired    = $true
    defenderEnabled           = $true
    antivirusRequired         = $true
    antiSpywareRequired       = $true
    rtpEnabled                = $true
  }
  Invoke-GraphJson -Method PATCH -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceCompliancePolicies/$($policy.id)" -Body $betaPatch | Out-Null

  Assign-CompliancePolicy -PolicyId $policy.id
  return [pscustomobject]@{
    name       = $policy.displayName
    id         = $policy.id
    action     = $action
    assignedTo = $windowsGroupName
  }
}

function Ensure-WindowsUpdateRing {
  $name = "Windows BYOD - Update Ring"
  $uri = "https://graph.microsoft.com/v1.0/deviceManagement/deviceConfigurations"
  $existing = Get-PolicyByName -Uri $uri -Name $name -ODataType "#microsoft.graph.windowsUpdateForBusinessConfiguration"

  $body = @{
    "@odata.type"                         = "#microsoft.graph.windowsUpdateForBusinessConfiguration"
    displayName                           = $name
    description                           = "Conservative Windows Update for Business ring for personal Windows devices."
    roleScopeTagIds                       = @("0")
    deliveryOptimizationMode              = "simpleDownload"
    prereleaseFeatures                    = "notAllowed"
    automaticUpdateMode                   = "autoInstallAtMaintenanceTime"
    microsoftUpdateServiceAllowed         = $true
    driversExcluded                       = $false
    installationSchedule                  = @{
      "@odata.type"    = "#microsoft.graph.windowsUpdateActiveHoursInstall"
      activeHoursStart = "08:00:00"
      activeHoursEnd   = "18:00:00"
    }
    qualityUpdatesDeferralPeriodInDays    = 3
    featureUpdatesDeferralPeriodInDays    = 14
    qualityUpdatesPaused                  = $false
    featureUpdatesPaused                  = $false
    businessReadyUpdatesOnly              = "businessReadyOnly"
    skipChecksBeforeRestart               = $false
    updateWeeks                           = "everyWeek"
    featureUpdatesRollbackWindowInDays    = 10
    engagedRestartDeadlineInDays          = 7
    engagedRestartSnoozeScheduleInDays    = 2
    engagedRestartTransitionScheduleInDays = 2
    deadlineForFeatureUpdatesInDays       = 7
    deadlineForQualityUpdatesInDays       = 3
    deadlineGracePeriodInDays             = 2
    postponeRebootUntilAfterDeadline      = $true
    autoRestartNotificationDismissal      = "user"
    scheduleRestartWarningInHours         = 8
    scheduleImminentRestartWarningInMinutes = 30
    userPauseAccess                       = "disabled"
    userWindowsUpdateScanAccess           = "enabled"
    updateNotificationLevel               = "defaultNotifications"
    allowWindows11Upgrade                 = $true
  }

  if ($existing) {
    Invoke-GraphJson -Method PATCH -Uri "$uri/$($existing.id)" -Body $body | Out-Null
    $policy = Invoke-GraphJson -Method GET -Uri "$uri/$($existing.id)"
    $action = "existing/updated"
  } else {
    $policy = Invoke-GraphJson -Method POST -Uri $uri -Body $body
    $action = "created"
  }

  Assign-DeviceConfiguration -PolicyId $policy.id
  return [pscustomobject]@{
    name       = $policy.displayName
    id         = $policy.id
    action     = $action
    assignedTo = $windowsGroupName
  }
}

function Ensure-WindowsBitLockerProfile {
  $name = "Windows BYOD - BitLocker"
  $uri = "https://graph.microsoft.com/v1.0/deviceManagement/deviceConfigurations"
  $existing = Get-PolicyByName -Uri $uri -Name $name -ODataType "#microsoft.graph.windows10EndpointProtectionConfiguration"

  $body = @{
    "@odata.type"                           = "#microsoft.graph.windows10EndpointProtectionConfiguration"
    displayName                             = $name
    description                             = "Minimum BitLocker encryption profile for personal Windows devices."
    roleScopeTagIds                         = @("0")
    bitLockerDisableWarningForOtherDiskEncryption = $true
    bitLockerEncryptDevice                  = $true
    bitLockerRemovableDrivePolicy           = @{
      "@odata.type"                   = "microsoft.graph.bitLockerRemovableDrivePolicy"
      encryptionMethod                = "aesCbc256"
      requireEncryptionForWriteAccess = $false
      blockCrossOrganizationWriteAccess = $false
    }
  }

  if ($existing) {
    Invoke-GraphJson -Method PATCH -Uri "$uri/$($existing.id)" -Body $body | Out-Null
    $policy = Invoke-GraphJson -Method GET -Uri "$uri/$($existing.id)"
    $action = "existing/updated"
  } else {
    $policy = Invoke-GraphJson -Method POST -Uri $uri -Body $body
    $action = "created"
  }

  Assign-DeviceConfiguration -PolicyId $policy.id
  return [pscustomobject]@{
    name       = $policy.displayName
    id         = $policy.id
    action     = $action
    assignedTo = $windowsGroupName
  }
}

$results = [ordered]@{
  targetGroup = @{
    name = $windowsGroupName
    id   = $windowsGroupId
  }
  policies = @(
    Ensure-WindowsCompliancePolicy
    Ensure-WindowsUpdateRing
    Ensure-WindowsBitLockerProfile
  )
}

$results | ConvertTo-Json -Depth 30

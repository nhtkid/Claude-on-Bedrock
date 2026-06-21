$ErrorActionPreference = "Stop"
Connect-MgGraph -NoWelcome -ErrorAction SilentlyContinue | Out-Null

function Invoke-GraphJson {
  param([string]$Method, [string]$Uri, $Body = $null)
  if ($null -eq $Body) {
    return Invoke-MgGraphRequest -Method $Method -Uri $Uri
  }

  $json = $Body | ConvertTo-Json -Depth 20
  return Invoke-MgGraphRequest -Method $Method -Uri $Uri -Body $json -ContentType "application/json"
}

function Get-GroupByName([string]$Name) {
  $encoded = [System.Uri]::EscapeDataString("displayName eq '$Name'")
  $uri = "https://graph.microsoft.com/v1.0/groups?`$filter=$encoded&`$select=id,displayName,description,groupTypes,membershipRule,membershipRuleProcessingState"
  $res = Invoke-GraphJson -Method GET -Uri $uri
  return @($res.value)[0]
}

function Ensure-DynamicGroup {
  param([string]$Name, [string]$Description, [string]$Rule, [string]$Nickname)

  $existing = Get-GroupByName $Name
  if ($existing) {
    $patch = @{}
    if ($existing.description -ne $Description) { $patch.description = $Description }
    if ($existing.membershipRule -ne $Rule) {
      $patch.membershipRule = $Rule
      $patch.membershipRuleProcessingState = "On"
    }
    if ($patch.Count -gt 0) {
      Invoke-GraphJson -Method PATCH -Uri "https://graph.microsoft.com/v1.0/groups/$($existing.id)" -Body $patch | Out-Null
    }
    return [pscustomobject]@{ name = $Name; id = $existing.id; action = "existing/updated-if-needed"; rule = $Rule }
  }

  $body = @{
    displayName                   = $Name
    description                   = $Description
    mailEnabled                   = $false
    mailNickname                  = $Nickname
    securityEnabled               = $true
    groupTypes                    = @("DynamicMembership")
    membershipRule                = $Rule
    membershipRuleProcessingState = "On"
  }
  $created = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/groups" -Body $body
  return [pscustomobject]@{ name = $Name; id = $created.id; action = "created"; rule = $Rule }
}

$userRule = '(user.userType -eq "Member") -and (user.assignedPlans -any (assignedPlan.service -eq "SCO" -and assignedPlan.capabilityStatus -eq "Enabled"))'
$winRule = '(device.deviceManagementAppId -eq "0000000a-0000-0000-c000-000000000000") -and (device.deviceOSType -eq "Windows")'
$macRule = '(device.deviceManagementAppId -eq "0000000a-0000-0000-c000-000000000000") -and (device.deviceOSType -eq "macMDM") -and (device.deviceOwnership -eq "Personal")'

$groups = @()
$groups += Ensure-DynamicGroup -Name "Intune-BYOD-Users" -Description "Member users with an enabled Intune service plan. Used for BYOD enrollment and baseline app assignment." -Rule $userRule -Nickname "intune-byod-users"
$groups += Ensure-DynamicGroup -Name "Intune-BYOD-Windows" -Description "Windows devices enrolled in Microsoft Intune." -Rule $winRule -Nickname "intune-byod-windows"
$groups += Ensure-DynamicGroup -Name "Intune-BYOD-macOS" -Description "Personal macOS devices enrolled in Microsoft Intune." -Rule $macRule -Nickname "intune-byod-macos"

$userGroupId = ($groups | Where-Object name -eq "Intune-BYOD-Users").id
$windowsGroupId = ($groups | Where-Object name -eq "Intune-BYOD-Windows").id

function Get-MobileAppByName([string]$Name) {
  $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$select=id,displayName,publisher,publishingState,isAssigned,createdDateTime"
  $res = Invoke-GraphJson -Method GET -Uri $uri
  return @($res.value | Where-Object displayName -eq $Name | Sort-Object createdDateTime)[0]
}

function Ensure-MobileAppAssignment([string]$AppId, [string]$GroupId) {
  $body = @{
    mobileAppAssignments = @(
      @{
        "@odata.type" = "#microsoft.graph.mobileAppAssignment"
        intent        = "required"
        target        = @{
          "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
          groupId       = $GroupId
        }
      }
    )
  }
  Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceAppManagement/mobileApps/$AppId/assign" -Body $body | Out-Null
}

$apps = @()
$winAppName = "Microsoft 365 Apps - Windows"
$winApp = Get-MobileAppByName $winAppName
if (-not $winApp) {
  $winBody = @{
    "@odata.type"                         = "#microsoft.graph.officeSuiteApp"
    displayName                           = $winAppName
    description                           = "Microsoft 365 Apps for Windows BYOD devices enrolled in Intune."
    publisher                             = "Microsoft"
    isFeatured                            = $false
    privacyInformationUrl                 = "https://privacy.microsoft.com/privacystatement"
    informationUrl                        = "https://www.microsoft.com/microsoft-365"
    owner                                 = "Workplace Technology"
    developer                             = "Microsoft"
    notes                                 = "Created for the initial Intune BYOD baseline on 2026-06-14."
    autoAcceptEula                        = $true
    productIds                            = @("o365ProPlusRetail")
    excludedApps                          = @{
      "@odata.type"       = "microsoft.graph.excludedApps"
      access              = $true
      bing                = $true
      excel               = $false
      groove              = $false
      infoPath            = $true
      lync                = $true
      oneDrive            = $false
      oneNote             = $false
      outlook             = $false
      powerPoint          = $false
      publisher           = $true
      sharePointDesigner  = $true
      teams               = $false
      visio               = $true
      word                = $false
    }
    useSharedComputerActivation           = $false
    updateChannel                         = "current"
    officeSuiteAppDefaultFileFormat       = "officeOpenXMLFormat"
    officePlatformArchitecture            = "x64"
    localesToInstall                      = @("en-us")
    installProgressDisplayLevel           = "full"
    shouldUninstallOlderVersionsOfOffice  = $true
  }
  $winApp = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps" -Body $winBody
  $apps += [pscustomobject]@{ name = $winAppName; id = $winApp.id; action = "created"; publishingState = $winApp.publishingState }
} else {
  $apps += [pscustomobject]@{ name = $winAppName; id = $winApp.id; action = "existing"; publishingState = $winApp.publishingState }
}
Ensure-MobileAppAssignment -AppId $winApp.id -GroupId $windowsGroupId

$macAppName = "Microsoft 365 Apps - macOS"
$macApp = Get-MobileAppByName $macAppName
if (-not $macApp) {
  $macBody = @{
    "@odata.type"         = "#microsoft.graph.macOSOfficeSuiteApp"
    displayName           = $macAppName
    description           = "Microsoft 365 Apps for macOS BYOD devices enrolled in Intune."
    publisher             = "Microsoft"
    isFeatured            = $false
    privacyInformationUrl = "https://privacy.microsoft.com/privacystatement"
    informationUrl        = "https://www.microsoft.com/microsoft-365/mac/microsoft-365-for-mac"
    owner                 = "Workplace Technology"
    developer             = "Microsoft"
    notes                 = "Created for the initial Intune BYOD baseline on 2026-06-14."
  }
  $macApp = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceAppManagement/mobileApps" -Body $macBody
  $apps += [pscustomobject]@{ name = $macAppName; id = $macApp.id; action = "created"; publishingState = $macApp.publishingState }
} else {
  $apps += [pscustomobject]@{ name = $macAppName; id = $macApp.id; action = "existing"; publishingState = $macApp.publishingState }
}
Ensure-MobileAppAssignment -AppId $macApp.id -GroupId $userGroupId

function Get-EnrollmentConfigByName([string]$Name) {
  $res = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/deviceEnrollmentConfigurations"
  return @($res.value | Where-Object displayName -eq $Name)[0]
}

function Ensure-PlatformRestriction {
  param(
    [string]$Name,
    [string]$Description,
    [string]$PlatformType,
    [bool]$PlatformBlocked,
    [bool]$PersonalBlocked,
    [string]$OsMinimumVersion = ""
  )

  $restriction = Get-EnrollmentConfigByName $Name
  if (-not $restriction) {
    $restrictionBody = @{
      "@odata.type"                      = "#microsoft.graph.deviceEnrollmentPlatformRestrictionConfiguration"
      displayName                        = $Name
      description                        = $Description
      priority                           = 1
      roleScopeTagIds                    = @("0")
      deviceEnrollmentConfigurationType  = "singlePlatformRestriction"
      platformType                       = $PlatformType
      platformRestriction                = @{
        "@odata.type"                    = "microsoft.graph.deviceEnrollmentPlatformRestriction"
        platformBlocked                  = $PlatformBlocked
        personalDeviceEnrollmentBlocked  = $PersonalBlocked
        osMinimumVersion                 = $OsMinimumVersion
        osMaximumVersion                 = ""
      }
    }
    $restriction = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceEnrollmentConfigurations" -Body $restrictionBody
    $action = "created"
  } else {
    $action = "existing"
  }

  $assignBody = @{
    enrollmentConfigurationAssignments = @(
      @{
        "@odata.type" = "#microsoft.graph.enrollmentConfigurationAssignment"
        target        = @{
          "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
          groupId       = $userGroupId
        }
      }
    )
  }
  Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceEnrollmentConfigurations/$($restriction.id)/assign" -Body $assignBody | Out-Null

  return [pscustomobject]@{
    name        = $Name
    id          = $restriction.id
    action      = $action
    platform    = $PlatformType
    assignedTo  = "Intune-BYOD-Users"
  }
}

$restrictions = @()
$restrictions += Ensure-PlatformRestriction -Name "Intune-BYOD-Windows-Enrollment" -Description "Allows personally owned Windows devices for the BYOD desktop rollout." -PlatformType "windows" -PlatformBlocked $false -PersonalBlocked $false
$restrictions += Ensure-PlatformRestriction -Name "Intune-BYOD-macOS-Enrollment" -Description "Allows personally owned macOS devices for the BYOD desktop rollout. Requires Apple MDM Push certificate before Mac enrollment works." -PlatformType "mac" -PlatformBlocked $false -PersonalBlocked $false
$restrictions += Ensure-PlatformRestriction -Name "Intune-Mobile-iOS-Blocked" -Description "Blocks iOS/iPadOS enrollment during the initial desktop-only rollout." -PlatformType "ios" -PlatformBlocked $true -PersonalBlocked $true
$restrictions += Ensure-PlatformRestriction -Name "Intune-Mobile-Android-Blocked" -Description "Blocks Android device administrator enrollment during the initial desktop-only rollout." -PlatformType "android" -PlatformBlocked $true -PersonalBlocked $true
$restrictions += Ensure-PlatformRestriction -Name "Intune-Mobile-AndroidWork-Blocked" -Description "Blocks Android Enterprise work profile enrollment during the initial desktop-only rollout." -PlatformType "androidForWork" -PlatformBlocked $true -PersonalBlocked $true

[pscustomobject]@{
  groups                = $groups
  apps                  = $apps
  appAssignmentTarget   = @{ name = "Intune-BYOD-Users"; id = $userGroupId; intent = "required" }
  enrollmentRestrictions = $restrictions
} | ConvertTo-Json -Depth 20

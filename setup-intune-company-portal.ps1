$ErrorActionPreference = "Stop"

$tenantId = "00000000-0000-4000-8000-000000000000"
$appName = "Company Portal"
$packageIdentifier = "9WZDNCRFJ3PZ"

$requiredScopes = @(
  "DeviceManagementApps.ReadWrite.All",
  "DeviceManagementConfiguration.ReadWrite.All",
  "Device.Read.All",
  "Group.ReadWrite.All"
)

$context = Get-MgContext
$missingScopes = @()
if ($context) {
  $missingScopes = @($requiredScopes | Where-Object { $_ -notin $context.Scopes })
}

if (-not $context -or $missingScopes.Count -gt 0) {
  throw "No reusable Microsoft Graph context with required Intune app scopes is available. Sign in once to Microsoft Graph Command Line Tools in a persistent session, then rerun this script. This script will not start a device-code flow automatically."
}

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

function Get-CompanyPortalApp {
  $res = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$select=id,displayName,publisher,publishingState,isAssigned,createdDateTime"
  return @(
    $res.value |
      Where-Object {
        $_.displayName -eq $appName -or
        $_.displayName -eq "Microsoft Company Portal"
      } |
      Sort-Object createdDateTime
  )[0]
}

function Ensure-CompanyPortalApp {
  $existing = Get-CompanyPortalApp
  if ($existing) {
    return [pscustomobject]@{
      id              = $existing.id
      displayName     = $existing.displayName
      action          = "existing"
      publishingState = $existing.publishingState
      isAssigned      = $existing.isAssigned
    }
  }

  $body = @{
    "@odata.type"         = "#microsoft.graph.winGetApp"
    displayName           = $appName
    description           = "Microsoft Company Portal for Intune-enrolled Windows devices."
    publisher             = "Microsoft Corporation"
    isFeatured            = $false
    privacyInformationUrl = "https://privacy.microsoft.com/privacystatement"
    informationUrl        = "https://apps.microsoft.com/detail/9wzdncrfj3pz"
    owner                 = "Workplace Technology"
    developer             = "Microsoft Corporation"
    notes                 = "Created for the Intune Windows BYOD baseline."
    roleScopeTagIds       = @("0")
    packageIdentifier     = $packageIdentifier
    installExperience     = @{
      "@odata.type" = "microsoft.graph.winGetAppInstallExperience"
      runAsAccount  = "system"
    }
  }

  $created = Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps" -Body $body
  return [pscustomobject]@{
    id              = $created.id
    displayName     = $created.displayName
    action          = "created"
    publishingState = $created.publishingState
    isAssigned      = $created.isAssigned
  }
}

function Assign-ToAllDevices {
  param([Parameter(Mandatory = $true)][string]$AppId)

  $body = @{
    mobileAppAssignments = @(
      @{
        "@odata.type" = "#microsoft.graph.mobileAppAssignment"
        intent        = "required"
        target        = @{
          "@odata.type" = "#microsoft.graph.allDevicesAssignmentTarget"
        }
      }
    )
  }
  Invoke-GraphJson -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceAppManagement/mobileApps/$AppId/assign" -Body $body | Out-Null
}

function Wait-MobileAppPublished {
  param(
    [Parameter(Mandatory = $true)][string]$AppId,
    [int]$TimeoutSeconds = 300
  )

  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  do {
    $app = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$AppId"
    if ($app.publishingState -eq "published") {
      return $app
    }
    Start-Sleep -Seconds 10
  } while ((Get-Date) -lt $deadline)

  throw "Company Portal app $AppId did not reach publishingState 'published' within $TimeoutSeconds seconds. Current state: $($app.publishingState)."
}

$app = Ensure-CompanyPortalApp
$publishedApp = Wait-MobileAppPublished -AppId $app.id
Assign-ToAllDevices -AppId $app.id

$verified = Invoke-GraphJson -Method GET -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($app.id)?`$expand=assignments"

[pscustomobject]@{
  app = @{
    id              = $verified.id
    displayName     = $verified.displayName
    odataType       = $verified.'@odata.type'
    packageIdentifier = $verified.packageIdentifier
    publishingState = $verified.publishingState
    isAssigned      = @($verified.assignments).Count -gt 0
    graphIsAssignedFlag = $verified.isAssigned
  }
  action = $app.action
  assignments = @(
    $verified.assignments | ForEach-Object {
      [pscustomobject]@{
        intent     = $_.intent
        targetType = $_.target.'@odata.type'
        groupId    = $_.target.groupId
      }
    }
  )
} | ConvertTo-Json -Depth 20

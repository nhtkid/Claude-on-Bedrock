# Renders the secret-bearing Claude OTLP settings in memory and deploys them as a
# supplemental Intune PowerShell script. Requires cached Microsoft Graph auth and
# AWS admin credentials that can read the three /claude/demo/otlp-* parameters.

$ErrorActionPreference = 'Stop'

function Get-SsmValue([string]$Name, [switch]$Decrypt) {
    $arguments = @(
        'ssm', 'get-parameter',
        '--region', 'ap-southeast-2',
        '--name', $Name,
        '--query', 'Parameter.Value',
        '--output', 'text'
    )
    if ($Decrypt) { $arguments += '--with-decryption' }
    $value = & aws @arguments
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($value)) {
        throw "Could not read SSM parameter $Name"
    }
    return $value.Trim()
}

$endpoint = Get-SsmValue '/claude/demo/otlp-endpoint'
$token = Get-SsmValue '/claude/demo/otlp-token' -Decrypt
$apiKey = Get-SsmValue '/claude/demo/otlp-api-key' -Decrypt

$templatePath = Join-Path $PSScriptRoot 'Apply-Claude-Otel-Demo.template.ps1'
$rendered = (Get-Content -LiteralPath $templatePath -Raw).
    Replace('__OTLP_ENDPOINT__', $endpoint).
    Replace('__OTLP_TOKEN__', $token).
    Replace('__OTLP_API_KEY__', $apiKey)
$scriptContent = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($rendered))

Import-Module Microsoft.Graph.Authentication
Connect-MgGraph `
    -TenantId '00000000-0000-4000-8000-000000000000' `
    -Scopes @('DeviceManagementScripts.ReadWrite.All') `
    -NoWelcome `
    -ContextScope CurrentUser

if (-not (Get-MgContext)) {
    throw 'No cached Microsoft Graph context is available.'
}

$displayName = 'Claude Desktop - Configure CloudWatch Telemetry Demo'
$encodedName = [Uri]::EscapeDataString($displayName.Replace("'", "''"))
$listUri = "https://graph.microsoft.com/beta/deviceManagement/deviceManagementScripts?`$filter=displayName%20eq%20%27$encodedName%27"
$existing = (Invoke-MgGraphRequest -Method GET -Uri $listUri).value
foreach ($item in $existing) {
    Invoke-MgGraphRequest -Method DELETE -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceManagementScripts/$($item.id)"
}

$body = @{
    '@odata.type' = '#microsoft.graph.deviceManagementScript'
    displayName = $displayName
    description = 'Adds authenticated OTLP export from Claude Desktop to the CloudWatch demo backend.'
    scriptContent = $scriptContent
    runAsAccount = 'system'
    enforceSignatureCheck = $false
    fileName = 'Apply-Claude-Otel-Demo.ps1'
    roleScopeTagIds = @('0')
    runAs32Bit = $false
} | ConvertTo-Json -Depth 8

$script = Invoke-MgGraphRequest `
    -Method POST `
    -Uri 'https://graph.microsoft.com/beta/deviceManagement/deviceManagementScripts' `
    -Body $body `
    -ContentType 'application/json'

$assignment = @{
    deviceManagementScriptAssignments = @(
        @{
            '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'
            target = @{
                '@odata.type' = '#microsoft.graph.groupAssignmentTarget'
                groupId = '00000000-0000-4000-8000-000000000101'
            }
        }
    )
} | ConvertTo-Json -Depth 8

Invoke-MgGraphRequest `
    -Method POST `
    -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceManagementScripts/$($script.id)/assign" `
    -Body $assignment `
    -ContentType 'application/json' | Out-Null

Write-Output "Deployed supplemental Intune policy: $displayName ($($script.id))"

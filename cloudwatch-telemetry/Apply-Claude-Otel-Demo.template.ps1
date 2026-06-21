# Adds the CloudWatch OTLP demo settings to the existing Claude Desktop policy.
# The deployment process replaces the three __PLACEHOLDER__ values in memory;
# do not commit rendered credentials.

$ErrorActionPreference = 'Stop'

$policyPath = 'HKLM:\SOFTWARE\Policies\Claude'
New-Item -Path $policyPath -Force | Out-Null

$settings = [ordered]@{
    otlpEndpoint = '__OTLP_ENDPOINT__'
    otlpProtocol = 'http/json'
    otlpHeaders = '{"Authorization":"Bearer __OTLP_TOKEN__","x-api-key":"__OTLP_API_KEY__"}'
    otlpResourceAttributes = '{"deployment.environment":"demo","cloud.provider":"aws"}'
    otlpDesktopLogLevel = 'error'
}

foreach ($setting in $settings.GetEnumerator()) {
    New-ItemProperty -Path $policyPath -Name $setting.Key -Value $setting.Value -PropertyType String -Force | Out-Null
}

Write-Output 'Claude CloudWatch telemetry demo policy applied. Fully quit and reopen Claude Desktop.'

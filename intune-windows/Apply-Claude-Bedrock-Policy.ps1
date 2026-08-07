# Applies Claude Desktop managed policy for Amazon Bedrock.
# Intune: run as 64-bit PowerShell in system context.

$ErrorActionPreference = 'Stop'

$policyPath = 'HKLM:\SOFTWARE\Policies\Claude'
New-Item -Path $policyPath -Force | Out-Null

$settings = [ordered]@{
    inferenceProvider = 'bedrock'
    inferenceCredentialKind = 'interactive'
    inferenceBedrockRegion = 'ap-southeast-2'
    inferenceBedrockSsoStartUrl = 'https://d-xxxxxxxxxx.awsapps.com/start'
    inferenceBedrockSsoRegion = 'ap-southeast-2'
    inferenceBedrockSsoAccountId = '123456789012'
    inferenceBedrockSsoRoleName = 'BedrockClaudeSonnetUser'
    inferenceCustomHeaders = '{"X-Amzn-Bedrock-GuardrailIdentifier":"abcdefghijkl","X-Amzn-Bedrock-GuardrailVersion":"1"}'
    modelDiscoveryEnabled = 'false'
    inferenceModels = '[{"name":"au.anthropic.claude-sonnet-4-6","labelOverride":"Claude Sonnet 4.6 (Bedrock AU)"}]'
    disableDeploymentModeChooser = 'true'
    coworkTabEnabled = 'true'
    isClaudeCodeForDesktopEnabled = 'true'
    autoModeEnabled = 'false'
    disabledBuiltinTools = '["WebSearch"]'
    isLocalDevMcpEnabled = 'false'
    isDesktopExtensionEnabled = 'false'
    isDesktopExtensionSignatureRequired = 'true'
    managedMcpServers = '[{"name":"Microsoft 365","server":"microsoft365","tenantId":"00000000-0000-4000-8000-000000000000","clientId":"00000000-0000-4000-8000-000000000201","scope":"Mail.Read Mail.Read.Shared Calendars.Read Calendars.Read.Shared Files.Read.All Sites.Read.All Chat.Read OnlineMeetings.Read ChannelMessage.Read.All OnlineMeetingTranscript.Read.All","toolPolicy":{"chat_message_search":"allow","find_meeting_availability":"allow","outlook_calendar_search":"allow","outlook_email_search":"allow","read_resource":"allow","sharepoint_folder_search":"allow","sharepoint_search":"allow"}}]'
    deploymentOrganizationUuid = '00000000-0000-4000-8000-000000000501'
    disableEssentialTelemetry = 'false'
    disableNonessentialTelemetry = 'true'
    disableNonessentialServices = 'true'
    disableAutoUpdates = 'false'
    autoUpdaterEnforcementHours = '24'
    inferenceMaxTokensPerWindow = '200000'
    inferenceTokenWindowHours = '24'
    banner = '{"enabled":true,"text":"Claude via Amazon Bedrock - managed by Example Corp","backgroundColor":"#1F2937","textColor":"#FFFFFF"}'
}

foreach ($setting in $settings.GetEnumerator()) {
    New-ItemProperty -Path $policyPath -Name $setting.Key -Value $setting.Value -PropertyType String -Force | Out-Null
}

Write-Output "Claude Bedrock policy applied to $policyPath"

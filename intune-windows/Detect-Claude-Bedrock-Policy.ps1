# Detects whether the Claude Desktop Bedrock managed policy is present.
# Intune/Remediations: exit 0 = detected/compliant, exit 1 = not detected.

$policyPath = 'HKLM:\SOFTWARE\Policies\Claude'
$expected = @{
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
    coworkTabEnabled = 'true'
    isClaudeCodeForDesktopEnabled = 'true'
    disabledBuiltinTools = '["WebSearch"]'
    managedMcpServers = '[{"name":"Microsoft 365","server":"microsoft365","tenantId":"00000000-0000-4000-8000-000000000000","clientId":"00000000-0000-4000-8000-000000000201","scope":"Mail.Read Mail.Read.Shared Calendars.Read Calendars.Read.Shared Files.Read.All Sites.Read.All Chat.Read OnlineMeetings.Read ChannelMessage.Read.All OnlineMeetingTranscript.Read.All","toolPolicy":{"chat_message_search":"allow","find_meeting_availability":"allow","outlook_calendar_search":"allow","outlook_email_search":"allow","read_resource":"allow","sharepoint_folder_search":"allow","sharepoint_search":"allow"}}]'
}

try {
    $actual = Get-ItemProperty -Path $policyPath -ErrorAction Stop
    foreach ($key in $expected.Keys) {
        if ($actual.$key -ne $expected[$key]) {
            Write-Output "Mismatch: $key"
            exit 1
        }
    }

    Write-Output 'Claude Bedrock policy detected.'
    exit 0
}
catch {
    Write-Output "Claude Bedrock policy not detected: $($_.Exception.Message)"
    exit 1
}

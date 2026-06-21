# Claude Desktop via Amazon Bedrock - High Level Deployment Guide

## Assumptions

- Entra ID is already the IdP for AWS IAM Identity Center.
- Entra users/groups are SCIM-synchronized into IAM Identity Center.
- Target AWS region for this demo is `ap-southeast-2`.
- Target AWS account is `123456789012`.
- Pilot Entra/AWS group is `Claude-Bedrock-Pilot`.
- Existing IAM Identity Center permission set is `BedrockClaudeSonnetUser`.
- Deployment target is Intune-managed Windows and macOS devices.
- Claude Desktop 3P mode will expose both Cowork and Code tabs, with inference routed through Amazon Bedrock.

## Recommended Demo Flow

### 1. Confirm Bedrock Model Access

In AWS, open Amazon Bedrock in the target inference region and enable the Anthropic Claude models you plan to show.

For a clean first demo, use one Sonnet model/inference profile only. Record the exact inference profile ID, for example:

```text
apac.anthropic.claude-sonnet-...
```

If `ap-southeast-2` does not expose the desired model directly, use the AWS-provided cross-region inference profile that is valid for your region and account.

### 2. Validate IAM Identity Center Access

Confirm the synced AWS group is assigned to the AWS account with the `BedrockClaudeSonnetUser` permission set.

The permission set should allow, at minimum:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream"
      ],
      "Resource": "*"
    }
  ]
}
```

For Claude Code model discovery and cleaner startup behavior, also allow:

```json
{
  "Effect": "Allow",
  "Action": [
    "bedrock:ListInferenceProfiles",
    "bedrock:GetInferenceProfile"
  ],
  "Resource": "*"
}
```

Completed correction: the permission-set session duration is now 8 hours, matching the current Claude Desktop AWS sign-in guidance for a working day.

### 3. Add Guardrails If Needed

In Bedrock, create a Guardrail and publish a version. Guardrail cross-Region inference is optional and independent of model cross-Region inference; it is used for the guardrail service's own throughput and resilience.

For the Example Corp demo guardrail:

```text
Guardrail ID: abcdefghijkl
Guardrail ARN: arn:aws:bedrock:ap-southeast-2:123456789012:guardrail/abcdefghijkl
Guardrail version: 1
Region: ap-southeast-2
```

In Claude configuration, guardrails are passed as custom Bedrock headers on the Bedrock model invocation:

```json
{
  "inferenceCustomHeaders": {
    "X-Amzn-Bedrock-GuardrailIdentifier": "abcdefghijkl",
    "X-Amzn-Bedrock-GuardrailVersion": "1"
  }
}
```

Do not call the standalone `ApplyGuardrail` API from Claude Desktop. Claude Desktop uses the inline guardrail headers on its normal Bedrock inference request. The user's AWS role still requires the IAM action `bedrock:ApplyGuardrail` on the guardrail ARN.

Use a simple demo guardrail first, then expand later. Do not block too aggressively before the first end-to-end demo, or troubleshooting becomes noisy. Input tagging / selective content guarding is intentionally out of scope for the first demo.

### 4. Decide Cost and Usage Controls

Use three layers:

- Local app cap: configure `inferenceMaxTokensPerWindow` and `inferenceTokenWindowHours` for a per-device token ceiling.
- AWS budgets: create an AWS Budget for the Bedrock account/service with alert emails.
- Observability: send Claude Desktop/Cowork/Code OpenTelemetry to your collector if you want prompts, tool calls, and token counts outside AWS billing.

Per-user hard budgeting is not guaranteed from Bedrock billing alone. For true per-user chargeback, prefer IAM Identity Center per-user CloudTrail attribution plus app OpenTelemetry, or later introduce an LLM gateway/application inference profiles if you need strict allocation.

### 5. Configure Claude Desktop on an Evaluation Device

Install Claude Desktop, stay on the login screen, enable Developer Mode, then open:

```text
Developer -> Configure third-party inference
```

Set:

```text
Inference provider: Bedrock
Credential kind: Interactive sign-in
AWS region: ap-southeast-2
AWS SSO start URL: https://d-xxxxxxxxxx.awsapps.com/start
AWS SSO region: ap-southeast-2
AWS SSO account ID: 123456789012
AWS SSO role name: BedrockClaudeSonnetUser
Model list: <your Bedrock inference profile ID>
```

Recommended app policy:

```text
Enable tabs: Cowork and Code
Disable built-in WebSearch on Bedrock unless you route search through a gateway or MCP server
Set deploymentOrganizationUuid to a generated UUID
Set telemetry according to your demo/compliance stance
Set token window caps for pilot users
Add guardrail headers if using Bedrock Guardrails
```

Then export:

- macOS: `.mobileconfig`
- Windows: `.reg` or ADMX/Intune-ready settings

### 6. Configure Intune

Deploy the managed configuration before deploying the app where possible. This prevents users from landing in standard Claude sign-in by mistake.

Windows:

- Deploy Claude Desktop `.msix`.
- Deploy registry policy under `HKLM\SOFTWARE\Policies\Claude` for machine-wide policy.
- Scope app and configuration to `Claude-Bedrock-Pilot` or the matching Intune group.

macOS:

- Deploy Claude Desktop `.dmg` or packaged app.
- Deploy the `.mobileconfig` profile.
- Confirm the managed preference domain is `com.anthropic.claudefordesktop`.

### 7. Allow Network Egress

Use the Egress Requirements panel in Claude's configuration window as the source of truth. Expect to allow:

- Bedrock runtime endpoint for `ap-southeast-2`.
- IAM Identity Center OIDC and portal endpoints for `ap-southeast-2`.
- AWS access portal `*.awsapps.com`.
- Entra login endpoints.
- Optional Anthropic update/telemetry/download endpoints, depending on your policy.
- Your OpenTelemetry collector, if configured.

### 8. Validate End to End

On a managed device:

1. Sign in to Windows/macOS as a pilot Entra user.
2. Confirm Intune delivered Claude Desktop and the managed profile.
3. Launch Claude Desktop.
4. Open Cowork and choose Sign in with AWS.
5. Complete Entra-backed AWS SSO in the browser.
6. Run a simple prompt and confirm the response works.
7. Open the Code tab and run a simple coding request.
8. Use Help -> Troubleshooting -> Copy Managed Configuration Report to confirm the app read the managed policy and validated credentials.
9. Check AWS CloudTrail and Bedrock usage/cost telemetry after the test.

### 9. Recording Script

Suggested narration order:

1. "We already federated Entra to AWS IAM Identity Center and synchronized the pilot group."
2. "This permission set gives the synced group only Bedrock Claude inference access."
3. "Claude Desktop is deployed by Intune, but the important part is the managed 3P configuration."
4. "The app uses IAM Identity Center, so users do not need AWS CLI or shared API keys."
5. "The user signs in with corporate Entra credentials, receives temporary AWS credentials, and Claude routes inference to Bedrock."
6. "Cowork and Code share the same managed Bedrock configuration."
7. "Guardrails, token caps, telemetry, and network egress are all centrally controlled."

## Open Checks Before Recording

- Re-authenticate AWS CLI later only if you want CLI-based validation; console verification is complete.
- Test first Claude Desktop sign-in/invoke using `au.anthropic.claude-sonnet-4-5-20250929-v1:0`.
- Confirm whether the current inline policy includes `bedrock:GetInferenceProfile` and `bedrock:ListInferenceProfiles`.
- Decide whether the first demo uses Bedrock Guardrails or saves them for a second pass.
- Create AWS Budget alerts before inviting more users.

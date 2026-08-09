# Learning Journal

## 2026-06-12 to 2026-06-13: Entra federation to AWS IAM Identity Center for Bedrock

### Goal

Federate the example.com Microsoft Entra tenant with an AWS PAYG account so Entra users can sign in through AWS IAM Identity Center and receive limited Amazon Bedrock Claude Sonnet access.

### Tenant and account context

- Entra tenant display name: `Example Corp`
- Entra default domain: `example.com`
- Entra tenant ID: `00000000-0000-4000-8000-000000000000`
- AWS account ID: `123456789012`
- AWS account name: `ExampleAccount`
- AWS Organization ID: `o-exampleorgid`
- Region used for IAM Identity Center and Bedrock work: `ap-southeast-2`

### Tools installed/used

- AWS CLI v2 installed with Homebrew.
- Azure CLI installed with Homebrew.
- Microsoft Graph PowerShell modules installed, but Azure CLI + `az rest` became the preferred Microsoft Graph path.
- Browser automation used Edge through CDP/debugging port when console-only or interactive auth steps were required.

### Important auth lesson

Graph PowerShell and Azure CLI do not automatically inherit the existing M365 browser session. Earlier device-code attempts looped because the cached Microsoft account tile did not complete the device auth handoff. The working pattern was:

1. Start CLI auth.
2. Open the Microsoft login page in Edge.
3. Choose **Use another account** rather than the cached tile.
4. Enter `admin@example.com`.
5. Complete Authenticator approval.

### AWS foundation created

- AWS Organization created from the original single AWS account.
- IAM Identity Center organization instance enabled.
- IAM Identity Center instance ID: `ssoins-xxxxxxxxxxxxxxxx`
- IAM Identity Center instance ARN: `arn:aws:sso:::instance/ssoins-xxxxxxxxxxxxxxxx`
- Identity Store ID: `d-xxxxxxxxxx`
- AWS access portal: `https://ssoins-xxxxxxxxxxxxxxxx.portal.ap-southeast-2.app.aws`
- IPv4 portal: `https://d-xxxxxxxxxx.awsapps.com/start`

### Entra enterprise app

Created the official Microsoft gallery enterprise app:

- Display name: `AWS IAM Identity Center`
- Service principal object ID: `00000000-0000-4000-8000-000000000202`
- App/client ID: `00000000-0000-4000-8000-000000000203`
- Template used: `AWS IAM Identity Center (successor to AWS Single Sign-On)`
- Template ID: `21ed01d2-ec13-4e9e-86c1-cd546719ebc4`

The shorter `AWS IAM Identity Center` gallery template ID was hidden and failed through Graph with `Cannot create instance of a hidden application`.

### SAML configuration

Configured Entra SAML settings with AWS IAM Identity Center service provider metadata:

- AWS ACS URLs:
  - `https://ap-southeast-2.sso.signin.aws/platform/saml/acs/example-saml-connection`
  - `https://ap-southeast-2.signin.aws/platform/saml/acs/example-saml-connection`
- AWS issuer/entity ID: `https://ap-southeast-2.signin.aws.amazon.com/platform/saml/d-xxxxxxxxxx`
- AWS access portal sign-in URL: `https://ssoins-xxxxxxxxxxxxxxxx.portal.ap-southeast-2.app.aws`

Created Entra SAML signing certificate:

- Name: `CN=AWS IAM Identity Center example.com`
- Expires: `2029-06-12`

Uploaded Entra federation metadata into AWS IAM Identity Center and switched identity source to external IdP.

AWS now shows:

- Identity source: External identity provider
- Authentication method: SAML 2.0
- IdP sign-in URL: `https://login.microsoftonline.com/00000000-0000-4000-8000-000000000000/saml2`
- IdP issuer URL: `https://sts.windows.net/00000000-0000-4000-8000-000000000000/`

### SCIM provisioning

Enabled automatic provisioning in AWS IAM Identity Center and configured Entra provisioning.

- Entra provisioning template/job: `aWSSingleSignon`
- Provisioning scope: sync only assigned users/groups
- Assigned Entra group: `Claude-Bedrock-Pilot`
- Entra group object ID: `00000000-0000-4000-8000-000000000102`
- AWS synced group ID: `00000000-0000-4000-8000-000000000301`

Do not store the AWS SCIM bearer token in this repo. Generate a new one in AWS IAM Identity Center if it is ever needed again.

### Permission set and Bedrock access

Created IAM Identity Center permission set:

- Name: `BedrockClaudeSonnetUser`
- ARN: `arn:aws:sso:::permissionSet/ssoins-xxxxxxxxxxxxxxxx/ps-xxxxxxxxxxxxxxxx`
- Session duration: `PT8H`

Attached an inline policy allowing:

- Bedrock model/list/read actions.
- `InvokeModel` and `InvokeModelWithResponseStream` for Anthropic Claude Sonnet foundation models and inference profiles.

Assigned the permission set to:

- AWS account: `123456789012`
- AWS synced group: `Claude-Bedrock-Pilot`

### Verification completed

- Entra provisioning job successfully exported the group and users.
- AWS SSO test succeeded from Entra.
- AWS console confirmed identity source is external IdP and SCIM.
- Group-level view in AWS showed up-to-date user membership; the top-level Users page can visually lag.

### Mental model

- AWS Organization ID is stable for the AWS Organization.
- AWS account `123456789012` is the current management account and contains this demo's Bedrock-side configuration.
- IAM Identity Center instance `ssoins-xxxxxxxxxxxxxxxx` is an organization instance, not a per-account instance.
- Entra group membership controls who is entitled.
- IAM Identity Center account assignment controls which group gets access to which AWS account.
- Permission set controls what permissions those users receive inside the AWS account.
- The inline policy lists actions/resources, not users.

### 2026-06-13 AWS setup update

- Updated IAM Identity Center permission set `BedrockClaudeSonnetUser` session duration from 4 hours to 8 hours, matching Claude's Bedrock 3P guidance for AWS sign-in.
- AWS console showed reprovisioning completed successfully: 1 of 1 assigned accounts reprovisioned.
- Confirmed permission set status returned to `Provisioned`.
- Confirmed AWS account assignment: `ExampleAccount` / `123456789012` has `Claude-Bedrock-Pilot` assigned to `BedrockClaudeSonnetUser`.
- Confirmed inline policy already includes Bedrock read/model discovery actions plus Claude Sonnet invoke actions:
  - `bedrock:ListFoundationModels`
  - `bedrock:GetFoundationModel`
  - `bedrock:ListInferenceProfiles`
  - `bedrock:GetInferenceProfile`
  - `bedrock:GetFoundationModelAvailability`
  - `bedrock:InvokeModel`
  - `bedrock:InvokeModelWithResponseStream`
- Do not add `bedrock:Converse` or `bedrock:ConverseStream` to the inline policy; AWS policy validation rejects them as invalid IAM actions. The Converse APIs are authorized through `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream`.
- Bedrock Model access page in AWS now says the old model access workflow is retired; serverless foundation models are automatically enabled on first invoke in commercial Regions, with Anthropic potentially requiring use-case details for first-time users.
- AWS's Australia cross-Region inference profile for Claude Sonnet 4.5 is `au.anthropic.claude-sonnet-4-5-20250929-v1:0`.

### 2026-06-16 Claude Desktop SSO sign-in fix

- Claude Desktop sign-in failed in Entra with AADSTS50011 / error code `50011`.
- Entra app test had passed because the enterprise app contained the original AWS ACS URL:
  `https://ap-southeast-2.sso.signin.aws/platform/saml/acs/example-saml-connection`.
- Captured the live AWS IAM Identity Center SP-initiated AuthnRequest from `https://d-xxxxxxxxxx.awsapps.com/start`. AWS now sends:
  `https://ap-southeast-2.signin.aws/platform/saml/acs/example-saml-connection`.
- Added the live `signin.aws` ACS as an additional Reply URL on the Entra backing application object; the enterprise app now shows both Reply URLs.

### 2026-06-16 Claude Desktop second prompt Bedrock access issue

- After the Reply URL fix, Claude Desktop successfully signed in through AWS SSO and returned the first Bedrock-backed response.
- The next prompt failed with API Error `403`: missing AWS Marketplace permissions `aws-marketplace:ViewSubscriptions` and `aws-marketplace:Subscribe` needed to complete first-time model access for the selected third-party model.
- Diagnostics confirmed 3P mode, Bedrock provider, healthy reachability to Bedrock/SSO endpoints, and configured model `au.anthropic.claude-sonnet-4-6`.
- AWS behavior matches Bedrock model-access auto-enablement: initial calls may temporarily succeed while subscription is being finalized; if Marketplace/use-case prerequisites are missing, later calls return `AccessDeniedException`.
- Preferred production fix: have an admin enable/accept the model access agreement once for the AWS account, then end users do not need Marketplace subscription permissions.
- Fast pilot fix: temporarily or narrowly add Marketplace bootstrap permissions to the `BedrockClaudeSonnetUser` permission set, ideally scoped by `aws-marketplace:ProductId` once the product ID is confirmed.
- Corrected inline-policy draft: keep `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream`; remove invalid `bedrock:Converse` and `bedrock:ConverseStream`; add Marketplace bootstrap actions.
- Outcome: after updating the IAM Identity Center permission set with the Marketplace bootstrap actions, Claude Desktop Bedrock prompts worked successfully again.

### 2026-06-16 Claude Desktop Microsoft 365 local connector

- Created dedicated Entra app registration `Claude Desktop M365 Local`.
- Tenant ID: `00000000-0000-4000-8000-000000000000`.
- Client ID: `00000000-0000-4000-8000-000000000201`.
- App object ID: `00000000-0000-4000-8000-000000000204`.
- Enterprise app/service principal ID: `00000000-0000-4000-8000-000000000205`.
- Assigned Entra group `Claude-Bedrock-Pilot` (`00000000-0000-4000-8000-000000000102`) to the enterprise app.
- App registration is single-tenant (`AzureADMyOrg`), public client redirect URI `http://localhost`, no client secret.
- Added Microsoft Graph delegated scopes:
  - `User.Read`
  - `offline_access`
  - `Mail.Read`
  - `Mail.Read.Shared`
  - `Calendars.Read`
  - `Calendars.Read.Shared`
  - `Files.Read.All`
  - `Sites.Read.All`
  - `Chat.Read`
  - `OnlineMeetings.Read`
  - `ChannelMessage.Read.All`
  - `OnlineMeetingTranscript.Read.All`
- Admin consent must be granted in Entra for the app before all connector features work.
- Managed Claude Desktop connector config uses `managedMcpServers` with `server: "microsoft365"`.
- Explicit `scope` is present because channel messages and meeting transcripts are beyond standard read access.
- Configured `toolPolicy` only inside the Microsoft 365 server object, not globally, so it pre-approves only M365 connector tools:
  - `chat_message_search`
  - `find_meeting_availability`
  - `outlook_calendar_search`
  - `outlook_email_search`
  - `read_resource`
  - `sharepoint_folder_search`
  - `sharepoint_search`
- Verified local connector works well on Windows. Tool list does not map 1:1 to Graph permissions; OneDrive/SharePoint are exposed through SharePoint/file search plus `read_resource`.
- Windows registry policy path:
  `HKLM\SOFTWARE\Policies\Claude\managedMcpServers`.
- Pretty-print the deployed connector JSON on Windows:
  `(Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Claude').managedMcpServers | ConvertFrom-Json | ConvertTo-Json -Depth 20`.
- Intune objects updated:
  - Platform script `Claude Desktop - Apply Bedrock Managed Policy` (`00000000-0000-4000-8000-000000000601`).
  - Current remediation package `Claude Desktop - Bedrock Managed Policy Remediation` (`00000000-0000-4000-8000-000000000602`).
- Intune normalizes `runRemediationScript` to `false` for this remediation assignment, so `setup-intune-claude-remediation.ps1` now recreates the remediation package and uses the apply-policy script as both detection and remediation content. The detection phase is intentionally self-healing.
- On-demand remediation on `DESKTOP-197E6UF` completed successfully and the managed connector settings deployed.

### 2026-06-17 Claude Office add-ins via Bedrock Direct

- Office add-ins use a separate identity path from Claude Desktop. Desktop uses IAM Identity Center SAML/SCIM and an AWSReservedSSO role; Office add-ins use Microsoft Entra ID token -> AWS STS `AssumeRoleWithWebIdentity` -> IAM role -> Bedrock.
- Official Anthropic Claude CLI/wizard was not installed locally, so the setup was completed manually from Anthropic's official plugin instructions and manifest builder.
- Entra admin consent was granted for Anthropic's multi-tenant `Claude for Office` app:
  - App/client ID: `c2995f31-11e7-4882-b7a7-ef9def0a0266`.
  - Tenant service principal object ID: `00000000-0000-4000-8000-000000000206`.
- Created AWS IAM OIDC provider:
  - ARN: `arn:aws:iam::123456789012:oidc-provider/login.microsoftonline.com/00000000-0000-4000-8000-000000000000/v2.0`.
  - Audience: `c2995f31-11e7-4882-b7a7-ef9def0a0266`.
- Created IAM role `ClaudeOfficeBedrockAccess`:
  - ARN: `arn:aws:iam::123456789012:role/ClaudeOfficeBedrockAccess`.
  - Trust action: `sts:AssumeRoleWithWebIdentity`.
  - Trust condition: Entra OIDC token `aud` must equal Anthropic's Claude for Office app ID.
  - Default role max session duration remains 1 hour; consider increasing to 4 hours if reconnect friction becomes a demo or production issue.
- Created Office add-in manifests under `office-addin-bedrock/`.
  - Working deployed manifest: `office-addin-bedrock/manifest-us-east-1-v13.xml`.
  - `ap-southeast-2` failed with "Model unavailable in this region"; `us-east-1` worked.
  - M365 integrated-app uploads require bumping the XML `<Version>` before re-uploading an updated manifest.
  - M365/Office client cache and add-in propagation can lag; waiting eventually picked up v13.
- Important manifest environment fields:
  - `aws_role_arn=arn:aws:iam::123456789012:role/ClaudeOfficeBedrockAccess`.
  - `aws_region=us-east-1`.
  - `entra_sso=1`.
  - `auto_connect=1`.
  - `<Permissions>ReadWriteDocument</Permissions>` is what triggers Office's broad document permission prompt; there is no known manifest switch to silently auto-approve Claude modifying content.
- The add-in has a model picker. Model governance is enforced through the IAM role policy, not the manifest.
- CloudTrail confirmed the add-in invoked Bedrock as:
  - `arn:aws:sts::123456789012:assumed-role/ClaudeOfficeBedrockAccess/user@example.com`.
  - model ID: `us.anthropic.claude-sonnet-4-6`.
- Tightened the role inline policy `BedrockInvoke` to Claude Sonnet 4.6 only:
  - `arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-6`.
  - `arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-sonnet-4-6`.
  - `arn:aws:bedrock:us-east-2::foundation-model/anthropic.claude-sonnet-4-6`.
  - `arn:aws:bedrock:us-west-2::foundation-model/anthropic.claude-sonnet-4-6`.
- Outlook was not deployed through Bedrock Direct because the official Anthropic Office add-in path is for Word, Excel, and PowerPoint.
- If the Office add-in shows a stale "sign-in token expired" state, fully restart Office/WebView2 and clear the Office add-in/WebView cache before republishing. Republish only after confirming the XML version and waiting for propagation.

### Useful verification commands

```bash
az rest --method GET --uri 'https://graph.microsoft.com/v1.0/groups/00000000-0000-4000-8000-000000000102/members?$select=id,displayName,userPrincipalName,mail,userType'
```

```bash
az rest --method GET --uri 'https://graph.microsoft.com/v1.0/servicePrincipals/00000000-0000-4000-8000-000000000202/synchronization/jobs/<provisioning-job-id>'
```

```bash
aws sso-admin list-instances --region ap-southeast-2
aws identitystore list-groups --region ap-southeast-2 --identity-store-id d-xxxxxxxxxx
aws identitystore list-users --region ap-southeast-2 --identity-store-id d-xxxxxxxxxx
```

```bash
aws sso-admin list-account-assignments \
  --region ap-southeast-2 \
  --instance-arn arn:aws:sso:::instance/ssoins-xxxxxxxxxxxxxxxx \
  --account-id 123456789012 \
  --permission-set-arn arn:aws:sso:::permissionSet/ssoins-xxxxxxxxxxxxxxxx/ps-xxxxxxxxxxxxxxxx
```

### Next likely work

- Document network egress requirements for Claude Desktop, Office add-ins, Microsoft identity, AWS STS, and Bedrock endpoints.
- Add cost-management controls: budgets, alerts, CloudTrail/usage attribution, and model policy boundaries.
- Discuss Amazon Mantle as the next architecture topic.

### 2026-06-17 Claude Desktop Bedrock Guardrail demo

- Created Amazon Bedrock Guardrail `ClaudeDesktopDemoGuardrail` in `ap-southeast-2`.
- Guardrail ID: `abcdefghijkl`.
- Guardrail ARN: `arn:aws:bedrock:ap-southeast-2:123456789012:guardrail/abcdefghijkl`.
- Published guardrail version: `1`.
- Demo policy keeps the first pass simple:
  - Medium content filters for hate, insults, sexual, violence, misconduct, and input prompt attacks.
  - Custom blocked phrase: `EXAMPLE-GUARDRAIL-DEMO-BLOCK`.
  - Blocked input message: `This request was blocked by the Example Corp Bedrock guardrail.`
- Verified with `aws bedrock-runtime invoke-model`, not standalone `ApplyGuardrail`.
  - Allowed prompt returned normally with `amazon-bedrock-guardrailAction: NONE`.
  - Blocked prompt returned the configured blocked message with `amazon-bedrock-guardrailAction: INTERVENED`.
  - Guardrail trace confirmed full guarded character coverage for the tested request.
- Client-side setup for Claude Desktop should add Bedrock invocation headers:
  - `X-Amzn-Bedrock-GuardrailIdentifier: abcdefghijkl`
  - `X-Amzn-Bedrock-GuardrailVersion: 1`
- Anthropic's configuration reference confirms the managed key is `inferenceCustomHeaders`, represented as a JSON object of header names and values.

### 2026-06-20 Claude Desktop guardrail Intune deployment

- Added `inferenceCustomHeaders` to the Windows apply and detection policy scripts:
  - `X-Amzn-Bedrock-GuardrailIdentifier: abcdefghijkl`
  - `X-Amzn-Bedrock-GuardrailVersion: 1`
- Added narrowly scoped `bedrock:ApplyGuardrail` permission for the guardrail ARN to `BedrockClaudeSonnetUser`; permission-set reprovisioning succeeded.
- Recreated and assigned Intune remediation `Claude Desktop - Bedrock Managed Policy Remediation`.
- New remediation ID: `00000000-0000-4000-8000-000000000603`.
- Assignment remains the `Intune-BYOD-Windows` device group and runs hourly in system context.

### 2026-06-21 Office add-in US account-level guardrail enforcement

- Created `ClaudeOfficeDemoGuardrailUS` in `us-east-1` using the same demo filters and blocked messages as the APAC guardrail.
- Guardrail ID: `mnopqrstuvwx`.
- Guardrail ARN: `arn:aws:bedrock:us-east-1:123456789012:guardrail/mnopqrstuvwx`.
- Published version: `1`.
- Added a resource-based policy sharing `ApplyGuardrail` and `GetGuardrail` with account principal `arn:aws:iam::123456789012:root`.
- Added narrowly scoped `bedrock:ApplyGuardrail` permission to IAM role `ClaudeOfficeBedrockAccess` policy `BedrockInvoke`.
- Enabled account-level enforcement in `us-east-1`:
  - Configuration ID: `yzabcdefghij`.
  - System and messages: `COMPREHENSIVE`.
  - Included model identifiers: `us.anthropic.claude-sonnet-4-6` and `anthropic.claude-sonnet-4-6`.
- The inference-profile identifier alone did not intercept the live test; including the underlying foundation-model ID was required.
- Verified without client guardrail headers:
  - Blocked marker returned `amazon-bedrock-guardrailAction: INTERVENED` and the configured blocked message.
  - Harmless prompt returned normally with guardrail action `NONE`.

### 2026-08-09 Claude Apps Gateway self-contained implementation

- Express uses the smallest AWS-valid network skeleton: public, application, and isolated database subnets in each of two Availability Zones. The ALB and RDS DB subnet group need two AZs, while cost-bearing demo components remain single-copy where AWS permits: one NAT Gateway, VPN association, endpoint placement, gateway task, admin task, and Single-AZ RDS instance.
- Advanced mode chooses two through the number of AZs available in `ap-southeast-2`. VPC, subnet tiers, egress, VPN, endpoints, DNS, and certificate are complete ownership families: import the entire selected-AZ family or create the entire family; never mix imported and deployer-created members inside one family.
- Infrastructure is separated into network, private-access, and retained runtime stacks. The schema-v2 deployment journal records `created_by_deployment`, `imported_reused`, or `created_outside_gateway_stack` for each resource so dependency-ordered cleanup remains safe after partial failures.
- Generated Client VPN mutual-TLS certificates remain separate from gateway/admin TLS. The latter supports Route 53-validated public ACM, an imported matching certificate, or a documented private certificate with a SHA-256 fingerprint.
- Non-cloud validation passed for ShellCheck and all shell tests, TypeScript compilation, 20 Jest/CDK assertions, Express and mixed-family CDK synthesis, `go test ./...`, and five admin-console tests on Python 3.13.

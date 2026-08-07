# Claude Office Add-in Bedrock Direct Setup

Created on 2026-06-17 for the Example Corp / example.com pilot.

## Built resources

- AWS IAM OIDC provider:
  - `arn:aws:iam::123456789012:oidc-provider/login.microsoftonline.com/00000000-0000-4000-8000-000000000000/v2.0`
  - Client ID / audience: `c2995f31-11e7-4882-b7a7-ef9def0a0266`
- AWS IAM role:
  - `arn:aws:iam::123456789012:role/ClaudeOfficeBedrockAccess`
  - Trust action: `sts:AssumeRoleWithWebIdentity`
  - Trust boundary: Entra tenant `00000000-0000-4000-8000-000000000000` and Claude for Office app audience `c2995f31-11e7-4882-b7a7-ef9def0a0266`
- Inline IAM policy:
  - `BedrockInvoke`
  - Allows `bedrock:InvokeModel`, `bedrock:InvokeModelWithResponseStream`, and `bedrock:ApplyGuardrail`
  - Restricted to `us.anthropic.claude-sonnet-4-6` and its backing foundation-model ARNs in `us-east-1`, `us-east-2`, and `us-west-2`
  - Guardrail access restricted to `arn:aws:bedrock:us-east-1:123456789012:guardrail/mnopqrstuvwx`
- US account-level guardrail enforcement:
  - Guardrail: `ClaudeOfficeDemoGuardrailUS`
  - Guardrail ID/version: `mnopqrstuvwx` / `1`
  - Enforcement configuration ID: `yzabcdefghij`
  - Region: `us-east-1`
  - System and message handling: `COMPREHENSIVE`
  - Model scope includes the US inference profile and its underlying Claude Sonnet 4.6 model ID
- Entra service principal:
  - Display name: `Claude for Office`
  - App ID: `c2995f31-11e7-4882-b7a7-ef9def0a0266`
  - Service principal ID: `00000000-0000-4000-8000-000000000206`
- Generated Office manifest:
  - `manifest.xml`
  - Host support: Word, Excel, PowerPoint
  - Bedrock role: `arn:aws:iam::123456789012:role/ClaudeOfficeBedrockAccess`
  - Bedrock region: `us-east-1`
  - `entra_sso=1`

## Validation

- `npx -y office-addin-manifest validate office-addin-bedrock/manifest.xml`
- Result: manifest is valid for Word, Excel, and PowerPoint on Microsoft 365 desktop/web/Mac where supported.

## M365 deployment step

The Microsoft 365 Admin Center upload pane was opened but could not be completed reliably through browser automation. Finish manually:

1. Go to Microsoft 365 Admin Center > Settings > Integrated apps > Upload custom apps.
2. Set **App type** to **Office Add-in**.
3. Select **Upload manifest file (.xml) from device**.
4. Upload `office-addin-bedrock/manifest.xml`.
5. Assign to `Claude-Bedrock-Pilot`.
6. Finish deployment.

## Outlook status

Outlook was not generated or deployed. Anthropic's official manifest builder rejects Bedrock keys for the Outlook host because Bedrock direct is not currently supported for Claude for Outlook.

## Configurable manifest fields

Current manifest prepared for deployment: `manifest-us-east-1-v16.xml`.

- `<Version>`: bump before every M365 re-upload.
- `<DisplayName>`, `<Description>`, `<IconUrl>`, `<HighResolutionIconUrl>`, `Icon.*`: branding and icon assets.
- `<Hosts>`: Office apps covered by this manifest: Workbook, Document, Presentation.
- `<Permissions>`: Office document access prompt. Current value `ReadWriteDocument` allows Claude to read and modify the active document.
- `aws_role_arn`: AWS role assumed by the add-in.
- `aws_region`: Bedrock runtime region. Current value `us-east-1`.
- `entra_sso=1`: required for the Entra token to AWS STS flow.
- `auto_connect=1`: skips the connection form when enterprise config is complete.
- `disabled_features=skills.authoring`: disables skill authoring in the add-in.

The manifest does not enforce model selection. Model enforcement is handled by the IAM role policy.

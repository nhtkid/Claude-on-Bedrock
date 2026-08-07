# Claude Office Add-in Bedrock Direct Enterprise Rollout

Scope: Claude Office add-in for Word, Excel, and PowerPoint using Amazon Bedrock Direct. Outlook is out of scope.

## Part 1: Requests To Platform Teams

### Request To Entra Team

Please create a dedicated Entra app registration for the Claude Office add-in Bedrock Direct flow.

Configuration required:

- App registration type: Single tenant
- Supported account types: Accounts in this organizational directory only
- Platform: Single-page application
- Redirect URI:

```text
https://pivot.claude.ai/msal-redirect.html
```

API permissions:

- Microsoft Graph delegated permission:
  - `User.Read`

Admin action:

- Grant tenant-wide admin consent for the app.

Please provide back:

- Directory/tenant ID
- Application/client ID

Justification:

We already have an Entra app for the Claude Desktop Microsoft 365 local connector, but that app is for Microsoft Graph access from Claude Desktop. It carries Microsoft 365 data access permissions and is used by the desktop local connector.

The Office add-in Bedrock Direct flow has a different purpose. The add-in needs an Entra token whose audience identifies the Office add-in app. AWS STS will trust that token audience so the add-in can assume a Bedrock IAM role. Keeping this as a separate app avoids mixing Microsoft 365 data access with AWS role-assumption identity, and makes Conditional Access, consent, audit, and rollback cleaner.

### Request To AWS/Bedrock Team

Please create a dedicated IAM role for the Claude Office add-in Bedrock Direct flow.

Inputs from Entra:

- Directory/tenant ID: `<tenant-id>`
- Office add-in application/client ID: `<office-addin-client-id>`

Configuration required:

- IAM OIDC provider for:

```text
https://login.microsoftonline.com/<tenant-id>/v2.0
```

- IAM role, suggested name:

```text
ClaudeOfficeBedrockAccess
```

- Trust policy:
  - Principal: the IAM OIDC provider above
  - Action: `sts:AssumeRoleWithWebIdentity`
  - Condition: token audience must equal `<office-addin-client-id>`

- Permission policy:
  - `bedrock:InvokeModel`
  - `bedrock:InvokeModelWithResponseStream`
  - Scope resources to the approved Claude model or inference profile ARNs only

Please provide back:

- IAM role ARN
- AWS region for the Office add-in manifest
- Approved Claude model IDs or inference profile ARNs

Justification:

Claude Desktop already has a working Bedrock path, but the Office add-in uses a different authentication flow. Desktop uses the existing desktop SSO or packaged AWS authentication path. The Office add-in runs inside the Office task pane and uses Microsoft Entra ID to obtain a web identity token, then exchanges that token through AWS STS to assume an IAM role.

Because the trust model is different, the Office add-in needs its own IAM role with `sts:AssumeRoleWithWebIdentity`. Reusing the desktop role would mix two authentication patterns and make it harder to control model access, session duration, CloudTrail attribution, and rollback.

## Part 2: Manual Setup Guide

This is the manual version of what the Anthropic setup wizard would normally coordinate.

### Step 1: Confirm Deployment Scope

Confirm the rollout is:

- Word
- Excel
- PowerPoint
- Amazon Bedrock Direct
- No Outlook

The manifest to deploy is the Office task pane manifest, not the Outlook mail add-in manifest.

### Step 2: Entra Team Creates The Office Add-in App

The Entra team creates the dedicated single-tenant app registration with:

- SPA redirect URI: `https://pivot.claude.ai/msal-redirect.html`
- Delegated Graph permission: `User.Read`
- Tenant-wide admin consent

Output needed for the next step:

- Tenant ID
- Application/client ID

The application/client ID becomes the trusted token audience for AWS.

### Step 3: AWS Team Creates The IAM OIDC Provider

The AWS team creates an IAM OIDC provider for the Entra tenant:

```text
https://login.microsoftonline.com/<tenant-id>/v2.0
```

The provider audience/client ID should be:

```text
<office-addin-client-id>
```

Conceptually, this tells AWS:

```text
Trust tokens issued by this Entra tenant, but only when the token was issued for the Claude Office add-in app.
```

### Step 4: AWS Team Creates The Office Add-in IAM Role

The AWS team creates a new IAM role, for example:

```text
ClaudeOfficeBedrockAccess
```

Example trust policy shape:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<account-id>:oidc-provider/login.microsoftonline.com/<tenant-id>/v2.0"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "login.microsoftonline.com/<tenant-id>/v2.0:aud": "<office-addin-client-id>"
        }
      }
    }
  ]
}
```

### Step 5: AWS Team Adds Bedrock Invoke Permissions

The AWS team attaches a permission policy to the Office add-in role.

Example policy shape:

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
      "Resource": [
        "<approved-claude-model-or-inference-profile-arn>"
      ]
    }
  ]
}
```

The exact resource ARNs should match the company-approved Claude models and regions.

Output needed for manifest packaging:

- IAM role ARN
- AWS region
- Approved model/profile list

### Step 6: Generate Or Update The Office Manifest

The Office manifest needs the Bedrock Direct configuration values:

```text
aws_role_arn=<iam-role-arn>
aws_region=<aws-region>
entra_sso=1
auto_connect=1
```

If using a company-owned Entra app instead of Anthropic's default app, include the app/client ID according to the current Anthropic manifest generation path:

```text
graph_client_id=<office-addin-client-id>
```

Important packaging note:

Before production upload, validate with the current Anthropic add-in manifest tooling or Anthropic support that the company-owned Entra app client ID is applied to the Word/Excel/PowerPoint Office manifest. The reason is that Anthropic's Office add-in behavior can change, and the manifest must actually request tokens for the company-owned app, not Anthropic's default app.

### Step 7: Validate The Manifest

Validate the generated XML before upload.

```bash
npx --yes office-addin-manifest validate manifest.xml
```

If replacing an existing deployment, bump the manifest version before upload. Microsoft 365 caches add-ins by manifest ID and version.

Example:

```xml
<Version>1.0.0.14</Version>
```

### Step 8: Deploy Through M365 Integrated Apps

In Microsoft 365 Admin Center:

1. Go to Settings > Integrated apps.
2. Select Upload custom apps.
3. Choose Office Add-in.
4. Upload the Word/Excel/PowerPoint manifest XML.
5. Assign to a pilot group first.
6. Finish deployment.

Propagation can take time. In practice, the admin center may accept the upload before Office clients pick up the new manifest.

### Step 9: Pilot Test

Use a pilot user who is:

- Assigned the M365 integrated app
- Allowed to sign in to the Office add-in Entra app
- Allowed by Conditional Access
- On a network path that can reach the required endpoints
- Covered by the AWS role trust and Bedrock model policy

Expected end-user flow:

1. Open Word, Excel, or PowerPoint.
2. Open the Claude add-in.
3. Select or auto-connect to Bedrock.
4. Sign in with the Microsoft work account.
5. The add-in obtains an Entra token.
6. The add-in calls AWS STS `AssumeRoleWithWebIdentity`.
7. The add-in uses the temporary AWS credentials to call Amazon Bedrock.

### Step 10: Verify In AWS And Entra

AWS checks:

- IAM Identity providers: confirm the Entra OIDC provider exists.
- IAM role: confirm trust policy is scoped to the Office add-in app/client ID.
- IAM role permissions: confirm only approved Claude model/profile ARNs are allowed.
- CloudTrail: confirm Bedrock calls appear as assumed-role sessions for the Office add-in role.

Entra checks:

- App registration exists.
- Redirect URI is present.
- `User.Read` delegated permission has admin consent.
- Pilot users are allowed by assignment and Conditional Access.

### Step 11: Common Issues To Expect

Model unavailable:

- Usually region or inference-profile mismatch.
- Confirm the manifest `aws_region` matches the Bedrock model/profile region.
- Confirm the IAM role policy allows the exact model/profile the add-in is trying to use.

Sign-in succeeds but AWS denies access:

- Check IAM role trust policy.
- Confirm the token audience equals the Office add-in app/client ID.
- Confirm the AWS OIDC provider issuer URL matches the Entra tenant.

Manifest update does not appear:

- Bump the XML version.
- Wait for M365 propagation.
- Restart Office clients if needed.

Office asks for document access permission:

- This is expected for an add-in that can read and modify the open Office document.

### Final Inputs Checklist

From Entra:

```text
tenant_id=
office_addin_client_id=
```

From AWS:

```text
aws_role_arn=
aws_region=
approved_model_or_profile_arns=
```

Manifest parameters:

```text
aws_role_arn=<aws_role_arn>
aws_region=<aws_region>
entra_sso=1
auto_connect=1
graph_client_id=<office_addin_client_id>
```

https://claude.com/docs/office-agents/third-party-platforms
https://claude.com/docs/cowork/3p/connectors-m365#local-connector


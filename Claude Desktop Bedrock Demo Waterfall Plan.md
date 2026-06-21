# Claude Desktop with Amazon Bedrock Demo - Waterfall Plan

## Goal

Create a corporate-style demo showing an Intune-managed Windows device where Claude Desktop is deployed with Amazon Bedrock configuration, using Microsoft Entra ID as the corporate identity provider.

## Visual Diagram

Use this 16:9 slide for the YouTube demo: [Claude Desktop Bedrock Demo Waterfall Chart.svg](Claude%20Desktop%20Bedrock%20Demo%20Waterfall%20Chart.svg)

## Waterfall Plan

| Phase | Step | Workstream | Action | Depends On | Output / Done When |
|---:|---:|---|---|---|---|
| 1 | 1.1 | Microsoft tenant | Confirm your E5 license includes Intune rights | None | Intune admin center is accessible |
| 1 | 1.2 | Microsoft tenant | Create demo user | 1.1 | Demo user can sign in to Entra |
| 1 | 1.3 | Microsoft tenant | Create Entra security group `Claude-Bedrock-Pilot` | 1.1 | Group exists |
| 1 | 1.4 | Microsoft tenant | Add demo user to `Claude-Bedrock-Pilot` | 1.2, 1.3 | User is a group member |
| 2 | 2.1 | Intune | Enable MDM automatic enrollment | 1.1 | Windows devices can auto-enroll |
| 2 | 2.2 | Windows device | Prepare Windows 11 Pro/Enterprise demo machine | 2.1 | Clean demo machine available |
| 2 | 2.3 | Windows device | Entra join and Intune enroll the device | 1.2, 2.1, 2.2 | Device appears in Intune |
| 3 | 3.1 | AWS Bedrock | Pick Bedrock region | None | Region selected, e.g. `us-west-2` |
| 3 | 3.2 | AWS Bedrock | Confirm Claude model access in Bedrock | 3.1 | Claude model is available |
| 3 | 3.3 | AWS Bedrock | Record model/inference profile ID | 3.2 | Model ID saved for Claude config |
| 4 | 4.1 | AWS identity | Enable AWS IAM Identity Center | 3.1 | Identity Center enabled |
| 4 | 4.2 | Federation | Federate IAM Identity Center with Microsoft Entra ID | 1.1, 4.1 | AWS sign-in redirects to Entra |
| 4 | 4.3 | Federation | Configure SCIM provisioning from Entra to IAM Identity Center | 1.3, 4.2 | Users/groups sync to AWS |
| 4 | 4.4 | Federation | Confirm `Claude-Bedrock-Pilot` appears in IAM Identity Center | 4.3 | Group visible in AWS |
| 5 | 5.1 | AWS access | Create Bedrock permission set | 3.2, 4.1 | Permission set allows Bedrock invoke |
| 5 | 5.2 | AWS access | Assign synced group to AWS account + permission set | 4.4, 5.1 | Demo user has Bedrock access through group |
| 6 | 6.1 | Claude config | Install Claude Desktop on admin/evaluation machine | None | Claude Desktop opens |
| 6 | 6.2 | Claude config | Open third-party inference configuration | 6.1 | Bedrock config screen available |
| 6 | 6.3 | Claude config | Configure Bedrock with in-app AWS sign-in | 3.3, 5.2 | Test connection succeeds |
| 6 | 6.4 | Claude config | Export Windows managed configuration | 6.3 | `.reg` or Intune-ready config exported |
| 7 | 7.1 | Intune deployment | Package/deploy Claude Desktop to `Claude-Bedrock-Pilot` | 1.3, 2.3, 6.1 | App install policy assigned |
| 7 | 7.2 | Intune deployment | Deploy Claude Bedrock managed configuration to same group | 1.3, 6.4 | Config policy assigned |
| 7 | 7.3 | Validation | Sync Intune policies on demo device | 7.1, 7.2 | Claude app and config arrive |
| 8 | 8.1 | Demo validation | Sign in to Windows as demo user | 2.3, 7.3 | User reaches desktop |
| 8 | 8.2 | Demo validation | Launch Claude Desktop | 8.1 | Claude opens in managed 3P mode |
| 8 | 8.3 | Demo validation | Sign in to AWS/Bedrock through Entra-backed SSO | 5.2, 8.2 | AWS SSO succeeds |
| 8 | 8.4 | Demo validation | Run a simple Claude prompt using Bedrock | 8.3 | Successful Bedrock-backed response |
| 9 | 9.1 | Optional M365 connector | Consent Anthropic Microsoft 365 connector app | 1.1 | Connector app consented |
| 9 | 9.2 | Optional M365 connector | Register Claude Desktop public client app in Entra | 9.1 | Client ID and tenant ID available |
| 9 | 9.3 | Optional M365 connector | Request Anthropic allowlisting | 9.2 | Allowlisting requested |
| 9 | 9.4 | Optional M365 connector | Add M365 connector to Claude managed config | 9.3 | Connector appears in Claude |
| 9 | 9.5 | Optional M365 connector | User connects Microsoft 365 in Claude Desktop | 9.4 | Outlook/OneDrive/SharePoint/Teams connector works |
| 10 | 10.1 | Recording | Record final end-to-end demo | 8.4, optional 9.5 | Tutorial footage captured |

## Recommended Recording Order

| Segment | What to Show | Status |
|---:|---|---|
| 1 | Explain target architecture: Entra group controls Intune deployment and AWS Bedrock access | Not started |
| 2 | Show Entra group and demo user membership | Not started |
| 3 | Show Intune-enrolled Windows device | Not started |
| 4 | Show AWS IAM Identity Center federation and synced group | Not started |
| 5 | Show Bedrock permission set assignment | Not started |
| 6 | Show Claude Desktop managed configuration in Intune | Not started |
| 7 | Launch Claude Desktop on the managed Windows device | Not started |
| 8 | Sign in to Bedrock using AWS SSO backed by Entra | Not started |
| 9 | Run a prompt and explain inference is routed through Amazon Bedrock | Not started |
| 10 | Optional: connect Microsoft 365 connector and run a workplace prompt | Not started |

## Minimal Scope for First Successful Demo

| Must Have | Can Defer |
|---|---|
| Entra user and group | Autopilot |
| Intune enrollment | Conditional Access polish |
| Windows 11 demo machine | PrivateLink |
| AWS IAM Identity Center federation | Custom LLM gateway |
| SCIM group sync | Bootstrap server |
| Bedrock permission set | Office add-ins |
| Claude Desktop deployment | M365 connector |
| Claude Bedrock managed config | Advanced telemetry |

# Enterprise Claude on Amazon Bedrock

Reference architecture and deployment assets for running Claude Desktop and Claude for Office through Amazon Bedrock, with Microsoft Entra ID for workforce identity and Microsoft Intune for endpoint governance.

> This public repository contains sanitized examples. All tenant IDs, account IDs, domains, object IDs, URLs, guardrail IDs, and user identities are placeholders. Review every policy and manifest before deployment.

## Architecture at a glance

```mermaid
flowchart LR
  classDef user fill:#F4EEE8,stroke:#6B4F3F,color:#1F2937
  classDef microsoft fill:#E8F1FB,stroke:#2563EB,color:#172554
  classDef aws fill:#FFF4DE,stroke:#D97706,color:#451A03
  classDef control fill:#E9F7EF,stroke:#15803D,color:#052E16
  classDef observe fill:#F3E8FF,stroke:#7E22CE,color:#3B0764

  U["Managed employee"]:::user

  subgraph M365["Microsoft control plane"]
    ENTRA["Microsoft Entra ID<br/>identity, groups, Conditional Access"]:::microsoft
    INTUNE["Microsoft Intune<br/>app, policy, compliance"]:::microsoft
    OFFICE["Word · Excel · PowerPoint<br/>Claude task pane"]:::microsoft
  end

  subgraph CLIENT["Managed endpoints"]
    DESKTOP["Claude Desktop<br/>Cowork + Code"]:::control
    POLICY["Managed configuration<br/>models, limits, connectors, telemetry"]:::control
  end

  subgraph AWS["AWS security and inference plane"]
    IIC["IAM Identity Center<br/>SAML + SCIM"]:::aws
    STS["AWS STS<br/>web identity"]:::aws
    IAM["Least-privilege roles<br/>and permission sets"]:::aws
    BR["Amazon Bedrock<br/>Claude inference profiles"]:::aws
    GR["Bedrock Guardrails"]:::control
    OBS["API Gateway · Lambda<br/>CloudWatch telemetry"]:::observe
  end

  U --> ENTRA
  INTUNE --> POLICY --> DESKTOP
  ENTRA -->|"SAML sign-in + SCIM groups"| IIC --> IAM
  DESKTOP -->|"temporary AWS credentials"| IAM
  ENTRA -->|"OIDC token"| OFFICE --> STS --> IAM
  IAM --> BR
  GR -. "evaluates requests and responses" .-> BR
  DESKTOP -. "optional OTLP/HTTP" .-> OBS
```

The design deliberately separates three concerns:

| Plane | Responsibility | Primary controls |
|---|---|---|
| Identity | Establish who may use Claude through AWS | Entra groups, SAML, SCIM, OIDC audience checks, IAM Identity Center assignments |
| Endpoint | Deliver and constrain the client experience | Intune application deployment, managed preferences, compliance and remediation |
| Inference | Authorize models and govern prompts/responses | IAM least privilege, Bedrock inference profiles, Guardrails, CloudTrail and telemetry |

## Design goals

- Use workforce SSO and short-lived AWS credentials; never distribute static AWS access keys.
- Expose only approved Claude models and regions.
- Apply the same entitlement group across identity, endpoint deployment, and application access.
- Keep Desktop and Office authentication paths separate and auditable.
- Support centralized policy, usage limits, safety controls, and operational telemetry.
- Provide reusable examples without publishing organization-specific identifiers or credentials.

Non-goals include unrestricted model access, mobile enrollment, and Outlook Bedrock Direct support. The Apps Gateway subproject is a deployable reference baseline; it still requires organization-specific production review and live validation.

## Two supported access patterns

This repository now keeps the original direct-Bedrock design and the Apps Gateway
design as alternatives:

| Pattern | End-user identity | Best fit |
|---|---|---|
| Direct Bedrock | IAM Identity Center temporary AWS credentials | Managed clients that can hold an AWS session |
| Apps Gateway | Entra OIDC gateway token; no end-user AWS identity | Central policy, spend controls, telemetry and private admin UI |

The shared VPN/private-network prerequisite remains useful for the gateway pattern.
The gateway deployment imports that network rather than creating it.

## Identity and request flows

### Claude Desktop

```mermaid
sequenceDiagram
  autonumber
  actor User
  participant CD as Claude Desktop
  participant Entra as Microsoft Entra ID
  participant IIC as AWS IAM Identity Center
  participant BR as Amazon Bedrock
  participant GR as Bedrock Guardrail

  User->>CD: Open managed Claude client
  CD->>IIC: Begin interactive AWS sign-in
  IIC->>Entra: Redirect for SAML authentication
  Entra-->>IIC: Signed assertion for entitled user
  IIC-->>CD: Short-lived role credentials
  CD->>BR: Invoke approved inference profile
  BR->>GR: Evaluate governed content
  GR-->>BR: Allow, mask, or block
  BR-->>CD: Stream governed response
```

Entra remains the source of workforce identity. SCIM synchronizes selected users and groups into IAM Identity Center; account assignments map the synchronized pilot group to a Bedrock-only permission set.

### Claude for Office

The Office add-in uses a distinct trust path:

1. The add-in obtains an Entra OIDC token for its registered application audience.
2. AWS STS validates the tenant issuer and exact audience through an IAM OIDC provider.
3. `AssumeRoleWithWebIdentity` returns temporary credentials for a dedicated Office role.
4. The role may invoke only approved Bedrock inference profiles and Guardrails.

This separation prevents Microsoft Graph connector permissions, Desktop federation, and Office role assumption from collapsing into one oversized identity boundary.

## Security architecture

### Authorization layers

| Layer | Recommended boundary |
|---|---|
| Entra | Assignment-required enterprise apps and a dedicated pilot group |
| IAM Identity Center | Group-to-account assignment with a Bedrock-specific permission set |
| Office federation | Tenant-specific issuer plus exact OIDC `aud` condition |
| IAM | `InvokeModel` and streaming only for approved model/profile ARNs |
| Guardrails | Versioned content policy; explicit `ApplyGuardrail` permission where required |
| Endpoint | Machine-level managed policy; disable unmanaged connectors/extensions as needed |
| Telemetry | Authenticated ingestion, short retention, least-privilege access, prompt capture off by default |

### Trust boundaries and principal risks

| Risk | Design response |
|---|---|
| Long-lived credentials leak | Interactive SSO and STS temporary sessions only |
| User selects an unapproved model | Allowlist in managed configuration and resource-scoped IAM policy |
| Office token used by another app | Exact issuer and audience match in role trust policy |
| Safety policy bypass | Bedrock account-level or request-level Guardrail enforcement |
| Configuration drift | Intune detection/remediation scripts and managed-policy reporting |
| Sensitive prompt data in logs | Data minimization, authenticated OTLP endpoint, short retention, restricted log access |
| Public repository disclosure | Example identifiers, secret-file ignores, and pre-commit secret scanning |

## Endpoint configuration

The examples under `managed-config/` and `intune-windows/` cover:

- Bedrock provider and interactive IAM Identity Center sign-in.
- Fixed region, account, permission-set, and inference-profile values.
- Cowork and Code availability.
- Optional Microsoft 365 local connector policy.
- Extension and user-managed MCP restrictions.
- Per-device token-window controls.
- Optional Guardrail invocation headers.
- Optional OpenTelemetry export.

Deploy managed configuration before or with the Claude application so first launch enters the intended enterprise inference path.

## Observability

The `cloudwatch-telemetry/` sample accepts authenticated OTLP/HTTP JSON through API Gateway, normalizes it in Lambda, and stores operational events in CloudWatch Logs. Its dashboard demonstrates token usage, errors, latency, and estimated cost.

For production, prefer an enterprise OpenTelemetry collector or gateway, encrypt data in transit and at rest, restrict prompt/tool-event collection, define retention explicitly, and document who can query telemetry. CloudTrail remains the authoritative AWS control-plane audit source.

## Repository map

| Path | Purpose |
|---|---|
| `managed-config/` | Sanitized Windows registry and macOS configuration-profile examples |
| `intune-windows/` | Policy application, detection, platform enablement, and upload helpers |
| `office-addin-bedrock/` | Office manifest examples, IAM trust/invoke policy shapes, rollout runbook |
| `cloudwatch-telemetry/` | Optional telemetry ingestion demo and dashboard |
| `claude-apps-gateway/` | Redeployable Entra OIDC + private ECS gateway/admin-console baseline |
| `guardrail-*.json` | Guardrail creation, enforcement, and harmless test payload examples |
| `setup-intune-*.ps1` | Intune baseline automation examples |
| `Claude Desktop Bedrock High Level Deployment Guide.md` | Deployment and validation walkthrough |
| `LEARNING_JOURNAL.md` | Sanitized implementation decisions and operational lessons |

## Deployment order

```mermaid
flowchart LR
  A["1 · Establish Entra pilot group"] --> B["2 · Configure IAM Identity Center<br/>SAML + SCIM"]
  B --> C["3 · Create scoped AWS<br/>permission sets and roles"]
  C --> D["4 · Enable approved Bedrock<br/>models and Guardrails"]
  D --> E["5 · Customize and validate<br/>managed configuration"]
  E --> F["6 · Deploy with Intune<br/>to pilot devices"]
  F --> G["7 · Validate Desktop and Office<br/>end to end"]
  G --> H["8 · Enable telemetry, alerts,<br/>and broader rollout"]
```

Use a pilot ring first. Validate sign-in, model invocation, Guardrail behavior, policy reporting, CloudTrail attribution, endpoint compliance, rollback, and access removal before expanding scope.

## Customize safely

Replace example values only in a private deployment branch or secure delivery pipeline:

| Example | Replace with |
|---|---|
| `123456789012` | AWS account ID |
| `00000000-0000-4000-8000-000000000000` | Entra tenant ID |
| `d-xxxxxxxxxx` | IAM Identity Center start URL identifier |
| `abcdefghijkl` / `mnopqrstuvwx` | Bedrock Guardrail IDs |
| `example.com` / `Example Corp` | Approved organization values |

Do not commit SCIM bearer tokens, OAuth tokens, AWS keys, certificates, rendered telemetry headers, API keys, or real user identities. Store secrets in AWS Systems Manager Parameter Store, Secrets Manager, or the organization’s approved vault.

## Validation checklist

- JSON and XML parse successfully.
- PowerShell scripts pass static analysis and are tested in a disposable tenant/device ring.
- Office manifests pass `office-addin-manifest validate` after real values are injected.
- IAM policies pass Access Analyzer and contain the exact intended resources.
- Entra provisioning and IAM Identity Center assignments contain only approved groups.
- Bedrock requests succeed for allowed content and are blocked by the test Guardrail marker.
- CloudTrail shows the expected federated or web-identity principal.
- A repository secret scanner reports no credentials or organization-specific identifiers.

## Operational notes

- Region and model availability vary; align the client region, inference profile, IAM resources, and Guardrail region.
- Microsoft Graph `beta` endpoints appear in some examples and require additional change control.
- Dynamic group evaluation, SCIM provisioning, Intune delivery, and Office manifest propagation are asynchronous.
- Example policies are a starting point, not a compliance certification. Review them with cloud security, identity, endpoint, privacy, and legal owners.

## License and trademarks

No license is granted unless a `LICENSE` file is added. Claude and Anthropic are trademarks of Anthropic PBC; Amazon Bedrock and AWS are trademarks of Amazon Web Services; Microsoft, Entra, Intune, and Microsoft 365 are trademarks of Microsoft.

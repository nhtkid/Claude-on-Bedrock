# Claude Apps Gateway on AWS with Microsoft Entra ID

A reusable deployment of Claude Apps Gateway on Amazon Bedrock for organizations using Microsoft Entra ID. It provides private access, centralized model policy, spend controls, telemetry, and an administrative web interface without giving end users AWS accounts or credentials.

> This project is under active deployment validation. It is a reference implementation, not an AWS- or Anthropic-supported product. Review costs, IAM, networking, data retention, and identity policy before production use.

## Quick Start

With the [private network prerequisites](claude-apps-gateway/docs/vpn-prerequisite.md) ready, start the interactive deployer:

```bash
git clone https://github.com/nhtkid/Claude-on-Bedrock.git
cd Claude-on-Bedrock/claude-apps-gateway
./deploy.sh
```

The deployer first checks the workstation. On macOS with Homebrew it offers to install supported missing tools and can open Docker Desktop; otherwise it exits with clear installation guidance. It then creates `.env` automatically, prompts for an AWS profile and missing configuration, renews IAM Identity Center or AWS CLI console-login sessions when required, detects tagged network resources as suggested defaults, validates the cloud prerequisites, and asks for confirmation before changing either environment. A failed preflight or deployment can be corrected and rerun with the same `.env`. Every run writes a non-secret `deployment-summary.json` with stack status, outputs, resource IDs, Entra identifiers, endpoints, and the cleanup command.

For the full input list and first-deployment checks, see the [deployment guide](claude-apps-gateway/docs/deployment.md).

## What it deploys

The tailored AWS CDK stack imports an existing VPC and creates:

- A private IPv4 Application Load Balancer with separate gateway and admin hostnames.
- Claude Apps Gateway and the private admin console on Amazon ECS Fargate.
- PostgreSQL 16 on Amazon RDS for spend limits and audit data.
- Immutable Amazon ECR repositories for the gateway and admin images.
- AWS Secrets Manager secrets for OIDC, JWT signing, database credentials, and admin sessions.
- Least-privilege ECS roles for Amazon Bedrock invocation and administration.
- Private Route 53 aliases and optional AWS service VPC endpoints.
- CloudWatch logs, structured administrative events, and gateway metrics.

It deliberately does not create AWS Client VPN, Direct Connect, Transit Gateway, public subnets, or NAT gateways.

```mermaid
flowchart LR
  User["Managed user"] -->|"Private network"| ALB["Internal Application Load Balancer"]
  ALB --> Gateway["Claude Apps Gateway<br/>ECS Fargate"]
  ALB --> Admin["Private admin console<br/>ECS Fargate"]
  User -->|"OIDC sign-in"| Entra["Microsoft Entra ID"]
  Entra --> Gateway
  Gateway --> RDS["RDS PostgreSQL"]
  Gateway --> VPCE["Bedrock Runtime<br/>interface VPC endpoint"]
  VPCE --> Bedrock["Amazon Bedrock<br/>approved Claude profiles"]
  Gateway --> CW["CloudWatch<br/>logs and metrics"]
  Admin -->|"Authorized administration"| Gateway
```

## Identity model

The deployment operator signs in to AWS and Microsoft Entra using local CLI sessions. The deployer uses those sessions to create resources but does not store their access tokens.

The deployer creates a dedicated, single-tenant Entra OIDC application with assignment required and two app roles:

- `ClaudeGateway.User`
- `ClaudeGateway.Admin`

End users authenticate only with Entra. The gateway's ECS task role invokes Amazon Bedrock on their behalf, so users receive no AWS identity or credentials.

### Sign-in and inference flow

The Claude client uses the gateway's OAuth device-authorization flow. Entra authenticates the user and supplies the assigned app roles; the gateway then issues its own short-lived bearer token. The admin console uses the same sign-in flow and requires `ClaudeGateway.Admin` before making administrative API calls.

```mermaid
sequenceDiagram
  autonumber
  actor User
  participant Client as Claude client
  participant Gateway as Private Apps Gateway
  participant Entra as Microsoft Entra ID
  participant DB as RDS PostgreSQL
  participant Bedrock as Bedrock via interface endpoint
  participant CW as CloudWatch

  User->>Client: Connect to the private gateway
  Client->>Gateway: POST /oauth/device_authorization
  Gateway-->>Client: Verification URL and user code
  User->>Gateway: Open verification URL
  Gateway-->>User: Redirect to Entra
  User->>Entra: Sign in and satisfy tenant policy
  Entra-->>User: Return OIDC authorization response
  User->>Gateway: Complete OIDC callback
  Gateway->>Entra: Exchange code and validate identity
  Entra-->>Gateway: ID token with assigned app roles
  Client->>Gateway: Poll /oauth/token
  Gateway-->>Client: Short-lived gateway bearer token
  User->>Client: Send a prompt
  Client->>Gateway: Authenticated inference request
  Gateway->>Gateway: Enforce role and model allowlist
  Gateway->>DB: Check effective spend limit
  Gateway->>Bedrock: Invoke approved profile with ECS task role
  Bedrock-->>Gateway: Stream model response
  Gateway-->>Client: Stream response
  Gateway->>DB: Record usage and spend
  Gateway->>CW: Emit logs and metrics
```

## Prerequisites

### Deployment workstation

- AWS CLI with a deploy-capable profile or session.
- Azure CLI with authority to manage the dedicated Entra application.
- Node.js 20+, Docker, `jq`, `curl`, GnuPG, OpenSSL, and `uuidgen`.

Check the workstation without installing or launching anything:

```bash
cd Claude-on-Bedrock/claude-apps-gateway
./scripts/check-prerequisites.sh --check-only
```

### Existing AWS environment

- A VPC with DNS support and DNS hostnames enabled.
- Two private application subnets in distinct Availability Zones with outbound HTTPS to Entra.
- Two isolated database subnets in distinct Availability Zones.
- Private DNS, two internal hostnames, and a matching ACM certificate.
- AWS Client VPN or another private access path to the internal load balancer.
- Amazon Bedrock access and the configured AU inference profiles in `ap-southeast-2`.

The wizard validates this contract before deployment. See [VPN prerequisite](claude-apps-gateway/docs/vpn-prerequisite.md), [connectivity](claude-apps-gateway/docs/connectivity.md), and [known gotchas](claude-apps-gateway/docs/gotchas.md).

## How deployment works

The deployer separates validation, identity bootstrap, container supply chain, and infrastructure deployment so a failed phase can be corrected and rerun safely.

```mermaid
flowchart TD
  Start["Operator runs ./deploy.sh"] --> Wizard["Interactive wizard<br/>collect non-secret configuration"]
  Wizard --> Preflight["Read-only preflight<br/>AWS session · Entra tenant · VPC · DNS · TLS · Bedrock profiles"]
  Preflight --> Confirm{"Operator confirms<br/>account, tenant, network, and URLs"}
  Confirm -->|"Yes"| Identity["Microsoft Graph<br/>create or reuse OIDC app<br/>app roles and group assignments"]
  Confirm -->|"No"| Stop["Exit without deployment changes"]
  Identity --> Repos["CDK pass 1<br/>create immutable ECR repositories"]
  Repos --> Supply["Download pinned Claude release<br/>verify signed manifest and checksum"]
  Supply --> Images["Build content-addressed images<br/>push gateway and admin images to ECR"]
  Images --> Stack["CDK pass 2<br/>ALB · ECS · RDS · IAM · DNS · endpoints · CloudWatch"]
  Stack --> Secret["Write Entra client secret<br/>directly to Secrets Manager"]
  Secret --> Restart["Restart gateway service<br/>return private gateway and admin URLs"]
```

## Redeploy and remove

To apply source or configuration changes, rerun:

```bash
cd Claude-on-Bedrock/claude-apps-gateway
./deploy.sh
```

To remove only resources owned by the gateway stack:

```bash
./destroy.sh
```

To reconcile all resources created by a complete or interrupted run—including
its dedicated Entra app and generated local build artifacts—run:

```bash
./destroy.sh --all-created
```

Both modes retain the imported VPC, VPN, subnets, hosted zone, certificate, AWS
profile, and workstation tools. Preview cleanup with
`./destroy.sh --all-created --dry-run`. Read the [teardown guide](claude-apps-gateway/docs/teardown.md)
before deleting retained database data.

## First deployment checks

While connected to the private network:

```bash
curl -fsS "https://${GATEWAY_HOSTNAME}/.well-known/oauth-authorization-server"
curl -fsS "https://${ADMIN_HOSTNAME}/healthz"
claude /login
```

Verify that an assigned user can invoke approved models, an unassigned user is rejected, an administrator can open the console, spend controls persist, and CloudWatch receives logs and metrics.

## Repository map

| Path | Purpose |
|---|---|
| `claude-apps-gateway/deploy.sh` | Interactive AWS and Entra deployment orchestrator |
| `claude-apps-gateway/scripts/check-prerequisites.sh` | Workstation checker and optional macOS bootstrap |
| `claude-apps-gateway/destroy.sh` | Journal-driven cleanup for complete or partial runs |
| `claude-apps-gateway/.env.example` | Non-secret deployment contract |
| `claude-apps-gateway/cdk/` | Existing-VPC AWS CDK stack and gateway image |
| `claude-apps-gateway/admin-console/` | Private administrative web interface |
| `claude-apps-gateway/docs/` | Deployment, networking, operations, and teardown guidance |
| `claude-apps-gateway/workshop/` | Focused capability walkthroughs |
| `claude-apps-gateway/UPSTREAM.md` | AWS sample sources, pinned commits, and licences |

## Security and data handling

- `.env` contains deployment identifiers only and is ignored by Git.
- Entra client secrets are written directly to AWS Secrets Manager.
- AWS and Entra session tokens are not written to the repository.
- The browser receives an opaque admin session cookie rather than a gateway bearer token.
- Exposed models map to an explicit approved inference-profile allowlist.

## Attribution

See [`claude-apps-gateway/UPSTREAM.md`](claude-apps-gateway/UPSTREAM.md) for the AWS sample sources and retained licences. Claude and Anthropic are trademarks of Anthropic PBC; Amazon Bedrock and AWS are trademarks of Amazon Web Services; Microsoft and Entra are trademarks of Microsoft.

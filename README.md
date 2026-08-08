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

The deployer creates `.env` automatically, prompts for an AWS profile and missing configuration, starts AWS and Entra sign-in when required, validates the prerequisites, and asks for confirmation before changing either environment. A failed preflight or deployment can be corrected and rerun with the same `.env`.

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

## Prerequisites

### Deployment workstation

- AWS CLI with a deploy-capable profile or session.
- Azure CLI with authority to manage the dedicated Entra application.
- Node.js 20+, Docker, `jq`, `curl`, GnuPG, OpenSSL, and `uuidgen`.

### Existing AWS environment

- A VPC with DNS support and DNS hostnames enabled.
- Two private application subnets in distinct Availability Zones with outbound HTTPS to Entra.
- Two isolated database subnets in distinct Availability Zones.
- Private DNS, two internal hostnames, and a matching ACM certificate.
- AWS Client VPN or another private access path to the internal load balancer.
- Amazon Bedrock access and the configured AU inference profiles in `ap-southeast-2`.

The wizard validates this contract before deployment. See [VPN prerequisite](claude-apps-gateway/docs/vpn-prerequisite.md), [connectivity](claude-apps-gateway/docs/connectivity.md), and [known gotchas](claude-apps-gateway/docs/gotchas.md).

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

The imported VPC, VPN, subnets, hosted zone, and certificate remain. Read the [teardown guide](claude-apps-gateway/docs/teardown.md) before deleting retained database data or the Entra application.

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
| `claude-apps-gateway/destroy.sh` | Guarded stack teardown |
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

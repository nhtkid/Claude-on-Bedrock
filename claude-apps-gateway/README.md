# Claude Apps Gateway on AWS with Microsoft Entra ID

A reusable, Entra-focused deployment of Claude Apps Gateway on Amazon Bedrock. It combines the conventional ECS Fargate architecture from the AWS `anthropic-on-aws` worked example with the admin experience from the AWS seven-stack sample.

It is one tailored CDK stack, not a requirement to deploy all seven stacks from
the broader sample. The separate VPN prerequisite is imported through explicit
network inputs.

> This project is under active deployment validation. It is a reference implementation, not an AWS- or Anthropic-supported product. Review costs, IAM, networking, data retention and identity policy before production use.

## What it deploys

The deployment imports an existing VPC and creates:

- A private, IPv4-only Application Load Balancer with gateway and admin hostnames.
- A two-task Claude Apps Gateway ECS Fargate service.
- A one-task private admin-console service on the same ALB.
- PostgreSQL 16 on RDS in two supplied isolated subnets.
- ECR repositories for immutable gateway and admin images.
- Secrets Manager secrets for OIDC, gateway JWT signing, database credentials and opaque admin sessions.
- Least-privilege ECS roles for Bedrock invocation and admin model-catalog updates.
- Optional Bedrock Runtime, Secrets Manager, ECR, ECS, CloudWatch and S3 VPC endpoints.
- Route 53 private aliases for both services.
- An ADOT sidecar that forwards gateway metrics to CloudWatch.

It deliberately does **not** create AWS Client VPN, Direct Connect, Transit Gateway, public subnets or NAT gateways.

```mermaid
flowchart LR
  User["Managed user"] -->|"Entra-authenticated private network"| ALB["Internal ALB"]
  ALB --> Gateway["Claude Apps Gateway<br/>ECS Fargate"]
  ALB --> Admin["Private admin console<br/>ECS Fargate"]
  Gateway --> Entra["Microsoft Entra ID<br/>OIDC + app roles"]
  Gateway --> RDS["RDS PostgreSQL"]
  Gateway --> VPCE["Bedrock Runtime<br/>VPC endpoint"]
  VPCE --> Bedrock["Amazon Bedrock<br/>AU inference profiles"]
  Gateway --> ADOT["ADOT sidecar"] --> CW["CloudWatch"]
  Admin -->|"signed-in admin token"| Gateway
  Admin -->|"curated model-list update"| ECS["One ECS service"]
```

## Identity model

There are two different identities during setup and use:

- The deployment operator signs in to AWS and Microsoft Entra. The deployer uses those short-lived local CLI sessions to create resources and never stores their access tokens.
- End users sign in only to Entra through the gateway’s OIDC flow. They receive no AWS account, AWS role or AWS credentials. The gateway’s ECS task role invokes Bedrock on their behalf.

The deployer creates a single-tenant Entra application with two app roles:

- `ClaudeGateway.User`
- `ClaudeGateway.Admin`

The enterprise application requires assignment. Optional Entra group object IDs supplied during deployment are assigned to those roles. The gateway reads the Entra `roles` claim, and the `ClaudeGateway.Admin` role is checked again by the gateway on every admin API request.

The app requests Entra's optional `email` ID-token claim, with
`preferred_username` configured as the gateway fallback for workforce accounts
where `email` is absent.

## Existing-network contract

Before deployment, provide:

- One existing VPC with DNS support and hostnames enabled.
- Two private application subnets in distinct Availability Zones with outbound HTTPS to Microsoft Entra—normally through an existing NAT path.
- Two isolated database subnets in distinct Availability Zones.
- A private Route 53 hosted zone resolvable from developer devices.
- An ACM certificate covering both private hostnames.
- Either the dedicated security group attached to AWS Client VPN target associations, or an explicit private ingress CIDR.

For VPC-associated AWS Client VPN, using the Client VPN security group is preferred. IPv4 Client VPN traffic is source-NATed at the association ENI, so the client address pool is not the source observed by the ALB.

See [VPN prerequisite](docs/vpn-prerequisite.md) and [connectivity](docs/connectivity.md).

## Deployment

Prerequisites:

- AWS CLI with a deploy-capable profile or session.
- Azure CLI and an Entra role permitted to create applications and service principals.
- Node.js 20+, Docker, `jq`, `curl`, GnuPG, OpenSSL and `uuidgen`.
- Bedrock access and Anthropic first-time-use/Marketplace prerequisites completed.
- The exact `au.anthropic.*` inference profiles enabled in `ap-southeast-2`.

`deploy.sh` checks these workstation tools before collecting configuration. On
macOS with Homebrew it offers to install supported missing packages and can open
Docker Desktop. Run `./scripts/check-prerequisites.sh --check-only` for a
read-only report.

Start the wizard:

```bash
./deploy.sh
```

The wizard creates `.env` when needed, lists available AWS CLI profiles and
cloud resources, explains every input, and supplies examples/defaults. It detects
the VPC, Tier-tagged subnets, Availability Zones, route tables, and Client VPN
security group when the environment is unambiguous. It renews IAM Identity
Center sessions or uses the AWS CLI cross-device console-login flow, and starts
Entra device-code login when required. An AWS root
session is allowed with a prominent warning for test environments; a named role
remains strongly recommended. AWS network, DNS, TLS, egress, and Bedrock checks complete
before the first deployment write.

The deployer:

1. Prompts for missing non-secret inputs and validates AWS and Entra sessions.
2. Validates the existing VPC, subnets, hosted zone, certificate and AU Bedrock profiles.
3. Creates or reuses the dedicated Entra OIDC application and assigns optional groups.
4. Deploys the two ECR repositories.
5. Downloads the pinned Claude Code binary and verifies its signed manifest and SHA-256.
6. Builds and pushes content-addressed gateway and admin images.
7. Deploys ECS, ALB, RDS, IAM, secrets, DNS and optional endpoints with CDK.
8. Writes a newly created/rotated OIDC client secret directly to Secrets Manager and restarts the gateway.

At exit—success or failure—it writes `deployment-summary.json`, a non-secret
inventory containing the run phase, target account, stack status and resources,
Entra IDs, endpoints, imported prerequisites, images, and cleanup command.

`.env` contains only deployment identifiers and is gitignored. Entra client secrets, AWS tokens and gateway secrets are never written to it.

## Redeployment

Run `./deploy.sh` again with the same `.env`:

- The Entra application is reused.
- A new OIDC secret is created only when it has not yet been configured or `ROTATE_OIDC_SECRET=true`.
- Image tags include the relevant configuration/source hash.
- CDK updates the existing stack and performs ECS rolling deployments.
- `ENABLED_MODEL_IDS` in `.env` is the declarative baseline; a full redeploy resets the live admin selection to that value.

Set `RETAIN_DATA=true` before storing durable spend/audit data that must survive stack replacement. It enables RDS deletion protection, seven-day backups and snapshot-on-removal. The default `false` is intended for early experiments and clean teardown.

## Cleanup and interrupted runs

Preview the full scope, then remove deployer-owned resources:

```bash
./destroy.sh --all-created --dry-run
./destroy.sh --all-created
```

The journal is updated after each material creation step, so cleanup works when
only the Entra application, the ECR bootstrap pass, or part of the stack exists.
Full cleanup removes the gateway stack, its deployer-owned Entra application,
local image references, and generated build artifacts. It archives the journal
and `.env` under `.cleanup-archive/`.

Imported VPC/VPN resources, subnets, route tables, hosted zone, certificate, AWS
profile, and workstation tools are never removed. `CDKToolkit` is retained by
default because it can be shared; the separately guarded
`--include-cdk-bootstrap` option works only when the journal proves this deployer
created it. See [teardown](docs/teardown.md).

## Admin console

The private admin console provides:

- Effective spend dashboard.
- Organization, app-role/group and user spend limits.
- Gateway spend-limit audit history.
- A curated AU model selector.

Spend changes use the signed-in administrator’s gateway token, so the gateway performs authorization and records their OIDC subject. Model-list changes create a new revision of the existing standard ECS task definition and update only the gateway service. The console writes a structured CloudWatch audit event with the administrator and selected models.

The browser receives only a random opaque session cookie. The gateway bearer token remains in the single admin task’s memory; restarting that task signs administrators out.

## Data-residency boundary

The configuration uses:

```yaml
auto_include_builtin_models: false
```

Every exposed model must map to an explicit `au.anthropic.*` inference profile. The gateway task role permits AU inference-profile ARNs and allows foundation-model invocation only when the `bedrock:InferenceProfileArn` request context matches the AU profile.

The deployment preflight asks Bedrock to resolve every configured profile before creating the stack. Model availability changes over time; treat the checked profile list—not documentation screenshots—as authoritative.

## Local verification

No AWS account is required for the static test suite:

```bash
cd cdk
npm ci
npm run build
npm test -- --runInBand
go test configure-and-run.go configure-and-run_test.go

cd ..
bash test/prerequisites.test.sh
bash test/stamp-config.test.sh

cd admin-console
python3.12 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
PYTHONPATH=. .venv/bin/pytest -q tests
```

An end-to-end deployment must additionally validate VPN DNS, TLS, OIDC login, a minimal Bedrock invocation, admin authorization, spend limits, model update/rollback, CloudWatch telemetry and teardown/redeployment.

## Repository map

| Path | Purpose |
|---|---|
| `deploy.sh` | Interactive AWS + Entra deployment orchestrator |
| `scripts/check-prerequisites.sh` | Workstation checker and optional macOS bootstrap |
| `destroy.sh` | Journal-driven cleanup for complete or partial runs |
| `.env.example` | Non-secret deployment contract |
| `cdk/` | Existing-VPC CDK stack and hardened gateway image |
| `admin-console/` | Private FastAPI admin interface |
| `docs/` | Connectivity, VPN, deployment and operational notes |
| `workshop/` | Upstream capability walkthroughs retained for learning |
| `UPSTREAM.md` | Imported sources, commits and licences |

## Attribution

See [UPSTREAM.md](UPSTREAM.md). The gateway foundation retains its MIT licence, and the imported admin-console code retains its MIT No Attribution licence.

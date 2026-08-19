# Self-contained Claude Apps Gateway

This project deploys Claude Apps Gateway privately on Amazon Bedrock in `ap-southeast-2`, with Microsoft Entra OIDC for gateway identity. It preserves the private admin console, PostgreSQL spend controls, AU inference-profile restrictions, Secrets Manager, immutable ECR images, and CloudWatch/OTLP telemetry.

> Experimental reference implementation; not an AWS- or Anthropic-supported product. Express minimizes duplicate resources, but idle AWS charges remain and it is not highly available.

## Fastest demo

```bash
./deploy.sh
```

Choose **Express** and accept defaults. You provide an AWS profile, Entra tenant/domain, a DNS/TLS strategy, and final confirmation. The deployer creates everything else, including a mutual-TLS AWS Client VPN profile ready to import.

Validate the full guided plan without cloud writes:

```bash
./deploy.sh --plan-only
```

## Why Express still has six subnets

The ALB must use at least two Availability Zone subnets, and an RDS DB subnet group must cover at least two AZs even when the database instance is Single-AZ. Express therefore creates a small two-AZ skeleton while keeping cost-bearing components single-copy where AWS permits.

```mermaid
flowchart TB
  User["Laptop"] --> VPN["AWS Client VPN<br/>generated mutual TLS"]
  DNS["Private Route 53 DNS"] --> ALB

  subgraph VPC["Dedicated VPC"]
    ALB["Internal ALB<br/>inside VPC · spans both application subnets"]

    subgraph AZA["AZ A — active POC resources"]
      PubA["Public subnet A<br/>one NAT Gateway"]
      AppA["Application subnet A<br/>VPN association · tasks · endpoints"]
      DbA["Isolated DB subnet A<br/>Single-AZ RDS"]
    end
    subgraph AZB["AZ B — required network skeleton"]
      PubB["Public subnet B<br/>no NAT"]
      AppB["Application subnet B<br/>second ALB subnet"]
      DbB["Isolated DB subnet B<br/>DB subnet-group member"]
    end

    ALB -->|"targets tasks"| AppA
    ALB --- AppB
    AppA --> DbA
    AppA -->|"default route"| PubA
  end

  VPN --> AppA
  AppA -->|"private endpoint"| Bedrock["Amazon Bedrock<br/>AU profiles"]
  PubA -->|"NAT: OIDC/JWKS"| Entra["Microsoft Entra ID"]
```

[AWS ALB documentation](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/application-load-balancers.html) and [RDS VPC documentation](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_CreateDBInstance.html) describe those two-AZ requirements.

The Client VPN endpoint and private hosted zone are regional managed resources
associated with the VPC. Bedrock and Entra are external services. The internal
ALB, its zonal nodes, and their network interfaces remain inside the VPC.

## Express and Advanced

| Choice | Express | Advanced |
|---|---|---|
| AZ count | 2 | 2 through available AZ count |
| VPC | Create | Create or import |
| Subnet tiers | Create 2×3 complete set | Create/import every selected-AZ member |
| Managed egress | Create 1 NAT | Create/import; single or per AZ |
| Client VPN | Generated mutual TLS, 1 association | Create/import; 1 or per AZ |
| Interface endpoints | 1 AZ | 1 or every AZ; complete import supported |
| Gateway/admin tasks | 1 / 1 | Configurable |
| RDS | Single-AZ | Single-AZ or Multi-AZ |
| DNS/certificate | Guided choice | Create/import whole families |

Advanced selects VPC, subnet tiers, and managed egress independently. It can, for example, reuse a corporate VPC, create all six non-overlapping subnet members, and reuse one compatible NAT. Within each family, however, the operator selects one owner: a two-AZ application tier is either two imported subnets or two deployer-created subnets; one imported plus one created is rejected.

## TLS choices

- **Request public certificate (default):** use a controlled public Route 53 zone for ACM DNS validation. Gateway/admin records remain in a private zone.
- **Import certificate:** reuse one issued ACM certificate that covers both private hostnames.
- **No-domain private experiment:** generate/import a private gateway certificate, print its SHA-256 fingerprint, and expect a first-login fingerprint confirmation plus an admin-browser warning.

Client VPN certificates and gateway/admin certificates are always generated and tracked separately. See [certificates and DNS](docs/certificates-and-dns.md).

## Deployment behavior

The wizard:

1. Groups missing workstation prerequisites and offers supported macOS/Homebrew guidance.
2. Detects AWS profiles, supports IAM Identity Center and AWS CLI `login_session`, and uses `aws login --remote` for expired console-login sessions.
3. Authenticates Entra interactively; AWS CLI paging is disabled.
4. Reuses saved non-secret answers and warns prominently for AWS root.
5. Shows the AWS account, Region, Entra tenant, topology, TLS, redundancy, and cost-impacting choices before any cloud write.
6. Generates/imports dedicated VPN or private gateway certificates only after confirmation.
7. Deploys network, private-access, and runtime stacks; verifies the signed Claude manifest/checksum; builds `linux/amd64` images for Apple Silicon safety.
8. Creates the Entra OIDC app or verifies a compatible imported app without rewriting it; new role assignments are individually journaled. Secrets live only in Secrets Manager.
9. Emits a success/failure ownership summary and exact cleanup command.

See [deployment](docs/deployment.md), [VPN](docs/vpn.md), [connectivity](docs/connectivity.md), [costs](docs/costs.md), and [troubleshooting](docs/gotchas.md).

## Identity and Bedrock controls

- Entra app roles: `ClaudeGateway.User` and `ClaudeGateway.Admin`; assignment is required.
- End users receive gateway tokens, not AWS credentials.
- The gateway ECS task role permits only approved `au.anthropic.*` inference profiles and matching Anthropic foundation models.
- ECS execution and task roles remain separate.
- The internal ALB routes the admin hostname to the preserved private admin console.
- PostgreSQL stores spend counters/limits; admin changes remain auditable.

## Redeploy and cleanup

Rerun `./deploy.sh`; safe answers and owned resources are reused. State schema v2 records each resource's origin, owner, physical ID, status, and exact cleanup action, while schema-v1 journals are migrated in place.

```bash
./destroy.sh --all-created --dry-run
./destroy.sh --all-created
```

Cleanup deletes runtime, access, then network stacks and only journaled external resources. Imported resources are never deleted merely because their IDs appear in `.env`. Sensitive local VPN/private-TLS keys are removed, while `.env`, state, and summaries are archived under `.cleanup-archive/`.

## Local validation

```bash
shellcheck deploy.sh destroy.sh scripts/*.sh test/*.sh

cd cdk
npm ci
npm run build
npm test -- --runInBand
go test ./...

cd ..
for test_file in test/*.test.sh; do bash "$test_file"; done

cd admin-console
python3.13 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
PYTHONPATH=. .venv/bin/pytest -q tests
```

These checks do not deploy cloud resources. See [UPSTREAM.md](UPSTREAM.md) for the pinned AWS samples and retained licences.

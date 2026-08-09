# Guided deployment

## Start or validate

```bash
./deploy.sh
./deploy.sh --plan-only  # authenticate, resolve/validate answers, stop before writes
```

The wizard creates `.env` when absent and stores only non-secret resumable answers. Secrets, tokens, certificate private keys, and VPN private keys are never written there.

## Workstation preflight

The deployer groups checks for AWS CLI, Azure CLI, Docker, Node.js 20+, npm/npx, `jq`, `curl`, GnuPG, OpenSSL, and `uuidgen`. On macOS/Homebrew it offers supported installation guidance; other systems receive a grouped manual list.

```bash
./scripts/check-prerequisites.sh --check-only
```

AWS profiles are discovered. IAM Identity Center profiles use `aws sso login`. AWS CLI `login_session` profiles use a fresh `aws login --remote` flow when expired. `AWS_PAGER=""` prevents discovery output entering a pager. AWS root is permitted with a prominent warning.

The AWS operator needs CloudFormation/CDK, EC2/VPC/Client VPN, Route 53, ACM, ECS/ECR/ELB, RDS, IAM, Secrets Manager, CloudWatch, and Bedrock read/deploy authority appropriate to the selected families. The Entra operator needs authority to manage the dedicated app registration, service principal, credentials, app roles, and assignments.

## Express

Express asks only for:

1. AWS profile.
2. Entra tenant and allowed domain.
3. DNS/TLS strategy and domain inputs required by that strategy.
4. Final confirmation.

It automatically selects two AZs, a complete six-subnet VPC, one NAT, generated mutual-TLS Client VPN with one association, one-AZ endpoint placement, one gateway task, one admin task, and Single-AZ RDS. The ALB and RDS subnet group still span both AZs.

## Advanced

Advanced selects 2 through the number of available AZs and configures:

- VPC create/import.
- Complete three-tier subnet create/import. When creating inside an imported VPC, the wizard selects free non-overlapping `/24` CIDRs.
- Managed egress create/import; single or per-AZ NAT/targets. Routes added to imported route tables remain stack-owned child resources.
- Complete Client VPN/private-access create/import; single or per-AZ associations when created.
- Complete AWS endpoint create/import; single or per-AZ interface placement.
- Private hosted-zone create/import.
- Public DNS-validated, existing issued, or private experimental gateway TLS.
- Gateway/admin task counts and Single-AZ/Multi-AZ RDS.

Whole families can be mixed: imported VPC + created subnet tiers + imported egress is supported. Within a family, the selected-AZ set has one owner. For example, two imported application subnets cannot be combined with a third created subnet. Compatible `Tier=public`, `Tier=application`, and `Tier=database` tags are offered as defaults.

## Confirmation and writes

Before the first AWS or Graph resource write, the deployer displays AWS account/caller, Region, Entra tenant, family ownership, AZ/subnet counts, NAT/VPN/endpoint placement, TLS strategy, task/RDS redundancy, URLs, cost warning, and cleanup command.

After confirmation it:

1. Atomically journals external certificate creation/import.
2. Bootstraps CDK when required and deploys `ClaudeGatewayNetworkStack`.
3. Adds an individually owned association if a new VPC uses an imported private zone.
4. Creates immutable ECR repositories in the retained `ClaudeGatewayStack` bootstrap pass.
5. Creates the Entra OIDC application or verifies a compatible imported app. Missing group assignments are created as individually tracked child resources.
6. Verifies the signed Claude release manifest and SHA-256, then builds explicit `linux/amd64` images.
7. Deploys `ClaudeGatewayAccessStack` and the full `ClaudeGatewayStack`.
8. Writes the Entra secret directly to Secrets Manager, exports the VPN profile, and restarts the gateway baseline task definition.

Each material resource is journaled immediately. A failure writes `deployment-summary.json` with the failing phase, known physical IDs, ownership origins, statuses, cleanup actions, and exact cleanup command.

## Identity

The deployer creates a single-tenant Entra app with assignment required and roles:

- `ClaudeGateway.User`
- `ClaudeGateway.Admin`

Optional group object IDs are assigned to those roles. Existing compatible apps must already have the exact redirect URI, both roles, and assignment-required enabled. The deployer does not rewrite imported app settings. Imported apps are retained, newly created assignments are removable children, and the existing client secret is entered without saving it locally.

End users authenticate through Entra only. The gateway task role invokes approved Bedrock AU inference profiles on their behalf.

## Reruns

Rerun `./deploy.sh` with the same `.env`. Immutable image tags include content/configuration hashes. A new OIDC credential is created only when not configured or `ROTATE_OIDC_SECRET=true`. `ENABLED_MODEL_IDS` remains the source-controlled deployment baseline.

Set `RETAIN_DATA=true` only after reviewing the RDS deletion-protection/snapshot consequence in [teardown](teardown.md).

## First verification

Import/connect the generated VPN profile or connect corporate private access, then:

```bash
curl -fsS "https://${GATEWAY_HOSTNAME}/.well-known/oauth-authorization-server"
curl -fsS "https://${ADMIN_HOSTNAME}/healthz"
claude /login
```

Verify user/admin role separation, approved-model invocation, spend enforcement, RDS persistence, CloudWatch logs/metrics, and disconnection when private access is removed.

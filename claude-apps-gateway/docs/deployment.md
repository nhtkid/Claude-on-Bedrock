# Deployment guide

Use the repository-level interactive deployer:

```bash
./deploy.sh
```

The wizard creates `.env` automatically, describes each value, shows examples,
lists discoverable AWS choices, detects unambiguous Tier-tagged network defaults,
and saves non-secret answers for a safe rerun. AWS CLI paging is disabled inside
the wizard so discovery tables return directly to the next prompt. A failed
preflight or deployment can be corrected and rerun with the same `.env`.

## Workstation precheck

`deploy.sh` starts by checking AWS CLI, Azure CLI, Docker, Node.js 20+, `jq`,
`curl`, GnuPG, OpenSSL, `npm`, `npx`, and `uuidgen`. No AWS or Entra changes are
made during this check.

On macOS with Homebrew, the checker shows its package plan and asks before
installing supported missing tools. It never installs Homebrew itself. If Docker
Desktop is installed but stopped, it offers to open the application and asks the
operator to rerun after Docker reports ready. Other operating systems receive a
missing-tool report for their package manager.

Run only the read-only check with:

```bash
./scripts/check-prerequisites.sh --check-only
```

## Required authority

The deployment operator needs:

- An AWS session allowed to deploy the CDK bootstrap and stack resources: CloudFormation, ECS, ECR, ELBv2, RDS, IAM role/policy creation, Secrets Manager, Route 53, CloudWatch Logs and the requested VPC endpoints.
- A Microsoft Entra role allowed to create/update application registrations, service principals, credentials, app roles and group assignments.

The default OIDC client-secret lifetime is 180 days. Change
`ENTRA_SECRET_VALIDITY_DAYS` only to match an approved credential-rotation policy.

These are deployment permissions only. End users receive no AWS identity or credentials.
The wizard asks for an existing AWS CLI **profile name** (for example `default`
or `company-admin`), not an AWS username or a new name. If none exists, it stops
with guidance to run `aws configure sso`. AWS root-user sessions are allowed with
a prominent warning for test environments; use a named role/profile for reusable
or corporate deployments.

For IAM Identity Center profiles, an expired session launches `aws sso login`.
For AWS CLI `login_session` profiles (AWS CLI 2.32+), the wizard clears the stale
cache and launches `aws login --remote`; open its one-time URL, sign in, and paste
the returned authorization code into the same terminal. The remote flow avoids
stale default-browser cookies and local callback/firewall failures.

## Deployment phases

1. Collect non-secret configuration.
2. Authenticate AWS and warn when the selected profile is the AWS root user.
3. Detect and validate VPC/subnet ownership, managed Entra egress, hosted-zone association, ACM certificate and Bedrock profiles. Discoverable gaps are grouped before any deployment write.
4. Authenticate Entra, then confirm the target account, tenant and URLs before any write.
5. Create or reuse the Entra OIDC application.
6. On the first run only, CDK pass 1 creates the two ECR repositories.
7. Verify the signed Claude Code release manifest and binary checksum.
8. Stamp non-secret gateway configuration and build both images.
9. CDK pass 2 creates or updates the complete stack without removing a live environment first.
10. Create/rotate the Entra client secret only when required, write it directly to Secrets Manager and restart the gateway.

The OIDC secret workflow is resumable. `.env` records only whether a secret was successfully configured; it never records the secret value.

Every run updates `.deployment-state.json` after each material creation step. On
exit it produces `deployment-summary.json`, even after failure. The non-secret
summary includes the CloudFormation resource inventory, outputs/status, Entra
identifiers, endpoints, imported prerequisite IDs, images, and cleanup command.

## First deployment verification

While connected to the private network:

```bash
curl -fsS "https://${GATEWAY_HOSTNAME}/.well-known/oauth-authorization-server"
curl -fsS "https://${ADMIN_HOSTNAME}/healthz"
claude /login
```

Then verify:

- An assigned `ClaudeGateway.User` user can authenticate and invoke each enabled model.
- An unassigned user is rejected by Entra.
- A `ClaudeGateway.Admin` user can open the private admin console.
- A normal user cannot use the admin APIs.
- Spend limits and audit entries persist in PostgreSQL.
- A model change creates one new task-definition revision and completes an ECS rolling deployment.
- CloudWatch receives gateway logs, structured admin model-change events and OTLP metrics.

## Redeployment behavior

Run `./deploy.sh` after source or `.env` changes. Content-derived image tags prevent an unchanged tag from hiding a configuration update.

The declarative `ENABLED_MODEL_IDS` value wins on a full CDK redeploy. This deliberately provides a recovery baseline if the live admin selection becomes invalid.

Set `ROTATE_OIDC_SECRET=true` for an intentional rotation; the deployer resets the flag after a successful Secrets Manager update.

## Teardown

Run `./destroy.sh` to delete only `ClaudeGatewayStack`, or
`./destroy.sh --all-created` to reconcile a complete/interrupted run and also
remove its deployer-owned Entra app and generated local artifacts. Imported
network/DNS/certificate prerequisites remain. See [`teardown.md`](teardown.md).

## Known manual prerequisites

The deployer can detect but cannot universally approve:

- Corporate change-control and admin consent.
- DNS delegation/certificate ownership in another account.
- Anthropic first-time-use details and AWS Marketplace prerequisites.
- SCPs that block a destination Region used by an AU inference profile.
- VPN/DNS changes owned by another network team.

See [gotchas](gotchas.md) before the first live deployment.

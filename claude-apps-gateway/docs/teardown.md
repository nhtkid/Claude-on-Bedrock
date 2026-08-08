# Teardown and failed-run cleanup

The deployment journal records ownership after every material creation step.
Cleanup therefore works after a successful deployment or an interrupted run.

Preview the complete plan without changing either cloud:

```bash
./destroy.sh --all-created --dry-run
```

Remove everything uniquely owned by this deployer:

```bash
./destroy.sh --all-created
```

This removes `ClaudeGatewayStack`, its dedicated Entra app registration and
enterprise application, local image references, and generated build artifacts.
It archives `.env`, the journal, and recoverable generated files under
`.cleanup-archive/<UTC timestamp>/`. This keeps cleanup reversible while a future
run starts with a fresh configuration.

For stack-only teardown that keeps the Entra application and local artifacts:

```bash
./destroy.sh
```

Both commands verify the current AWS account against the journal, warn on an AWS
root-user session, show their scope, and require the stack name as confirmation.
`--dry-run` is safe to use first.

## Always retained

These imported/shared prerequisites are not owned by `ClaudeGatewayStack` and
are never removed by the normal cleanup paths:

- Existing VPC, AWS Client VPN, subnets, route tables, NAT/proxy path, and security groups.
- Route 53 hosted zone and ACM certificate; only stack-created alias records are removed.
- AWS CLI profiles, AWS/Entra sessions, workstation tools, and Docker Desktop.
- `CDKToolkit`, because a bootstrap stack can be shared by other CDK applications.

If the journal proves this deployer created `CDKToolkit`, include it explicitly:

```bash
./destroy.sh --all-created --include-cdk-bootstrap
```

This is intentionally opt-in. Deletion can fail when its shared asset bucket or
repository contains objects; inspect ownership before emptying shared assets.

## Data-retention guard

When `RETAIN_DATA=true`, RDS deletion protection prevents stack deletion. Keep
the database, or set `RETAIN_DATA=false`, rerun `./deploy.sh` to update the stack,
and verify an approved backup/export before cleanup. Changing the setting also
changes the database removal policy from snapshot to destroy; do not do this for
data you need to retain.

## Verify the boundary

After cleanup, confirm:

- `ClaudeGatewayStack` no longer exists.
- The dedicated Entra app is absent when `--all-created` was used.
- Imported VPN/network, hosted zone, certificate, and subnets remain.
- Required RDS snapshots or exported audit data exist.
- `.cleanup-archive/` contains the final non-secret journal for inspection.

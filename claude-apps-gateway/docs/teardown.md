# Ownership-safe teardown

Preview, then remove every deployer-owned resource:

```bash
./destroy.sh --all-created --dry-run
./destroy.sh --all-created
```

Schema v2 tracks each physical resource as `created_by_deployment`, `imported_reused`, or `created_outside_gateway_stack`, plus its owner, status, and exact cleanup action. Schema-v1 journals migrate without losing existing ownership fields.

## Deletion order

Full cleanup deletes:

1. `ClaudeGatewayStack` (runtime, ECR, ALB, ECS, RDS, IAM, secrets, records).
2. `ClaudeGatewayAccessStack` (created VPN, endpoints, private zone/certificate, access SGs/logs).
3. Individually journaled imported-zone VPC association, if present.
4. `ClaudeGatewayNetworkStack` (created VPC/subnets/routes/NAT, including owned routes in imported route tables).
5. Journaled external ACM certificates and VPN-profile secret.
6. Individually created Entra role assignments, then the Entra app only when it is marked deployer-managed.

The same process works after a pre-stack or partial-stack failure because planned stack ownership and external resources are journaled before/after each material operation. A failed deploy also reconciles AWS resources carrying the deployment-ID tag; cleanup refuses to archive state while any tagged survivor remains.

## Always retained

Any `imported_reused` VPC, subnet, route table, NAT/egress, Client VPN, security group, VPC endpoint, hosted zone, certificate, or Entra app remains. Cleanup never infers ownership from an ID in `.env` and never tags imported parents.

New routes, records, VPC associations, or Entra app-role assignments inside imported parents are individually tracked child changes and are removed without deleting the parent.

## Local recovery archive

After successful full cleanup, `.env`, `.deployment-state.json`, `deployment-summary.json`, and recoverable generated files move to `.cleanup-archive/<UTC timestamp>/`.

`.ovpn` profiles, VPN client keys, VPN CA/server keys, and private gateway TLS keys are sensitive. They are destroyed instead of archived.

## Stack-only and CDK bootstrap

`./destroy.sh` removes only the deployer-owned runtime stack. CDKToolkit remains because it may be shared. It can be included only if the journal proves this deployment created it:

```bash
./destroy.sh --all-created --include-cdk-bootstrap
```

## Retained data

`RETAIN_DATA=true` enables RDS deletion protection, longer backup retention, and snapshot removal policy. To delete, apply a reviewed change to `RETAIN_DATA=false` and verify required export/backup first. Cleanup refuses to bypass deletion protection.

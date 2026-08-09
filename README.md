# Claude Apps Gateway on AWS with Microsoft Entra ID

A reusable, private Claude Apps Gateway for Amazon Bedrock and Microsoft Entra ID. The guided deployer can create a complete experimental environment or safely reuse complete corporate resource families. End users authenticate with Entra and never receive AWS accounts or credentials.

> This public project is for experimentation. Review AWS cost, network, IAM, data-retention, certificate, and identity choices before production use. It is not an AWS- or Anthropic-supported product.

## Quick start

```bash
git clone https://github.com/nhtkid/Claude-on-Bedrock.git
cd Claude-on-Bedrock/claude-apps-gateway
./deploy.sh
```

Choose **Express** for the simplest demo. Press Return to accept its cost-conscious defaults. The wizard checks prerequisites as a group, authenticates AWS and Entra interactively, shows the account/tenant/resources/cost choices, and asks once before the first cloud write.

Express creates the required two-AZ network skeleton—public, application, and database subnets in both AZs—but only one NAT Gateway, one Client VPN association, one endpoint placement, one gateway task, one admin task, and Single-AZ RDS. The second AZ exists because an Application Load Balancer and an RDS DB subnet group each require subnets in at least two AZs; Express is not highly available.

Use **Advanced** to select 2 through the number of available AZs, scale redundancy, and create or import complete resource families. VPC, subnet tiers, and managed egress are independent choices, so whole families can be combined without ever splitting one family between corporate and deployer ownership.

Read the [project README](claude-apps-gateway/README.md), [deployment guide](claude-apps-gateway/docs/deployment.md), [architecture](claude-apps-gateway/docs/architecture.md), [cost notes](claude-apps-gateway/docs/costs.md), and [teardown guide](claude-apps-gateway/docs/teardown.md).

## Safe cleanup

```bash
./destroy.sh --all-created --dry-run
./destroy.sh --all-created
```

Every resource is journaled as `created_by_deployment`, `imported_reused`, or `created_outside_gateway_stack`. Full cleanup removes only the first and individually journaled external resources. Imported corporate infrastructure is retained. Local `.env`, state, and summaries are archived; VPN and private-TLS keys are destroyed rather than archived.

## Repository map

| Path | Purpose |
|---|---|
| `claude-apps-gateway/` | Guided deployer, CDK, runtime, admin console, tests, and docs |
| `LEARNING_JOURNAL.md` | Sanitized implementation journal |
| `claude-apps-gateway/UPSTREAM.md` | Pinned AWS sample sources and attribution |

The gateway keeps an internal IPv4 ALB, ECS/Fargate, isolated PostgreSQL, Secrets Manager, separate ECS execution/task roles, AU inference-profile IAM restrictions, private admin routing, spend controls, and CloudWatch/OTLP telemetry.

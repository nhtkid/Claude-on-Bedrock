# Deployment gotchas

These are the failure modes most likely to appear during the first live deploy.

## Private connectivity is a prerequisite

The ALB is internal and IPv4-only. A developer device must have both a private
route to the VPC and private DNS resolution for the gateway and admin hostnames.
Public exposure is not a substitute: Claude's gateway login checks the resolved
address and rejects public destinations.

For AWS Client VPN, allow ALB ingress from the security group attached to the VPN
target association. Client traffic is source-NATed at the association ENI, so the
client CIDR is usually not the source the ALB observes.

## Application subnets still need internet egress

VPC endpoints keep AWS service traffic private, but OIDC discovery, authorization,
token exchange and JWKS retrieval go to Microsoft Entra over public HTTPS. The ECS
application subnets therefore need an existing NAT, firewall or proxy egress path.
The database subnets do not.

## DNS and certificate names must agree

The private hosted zone must be associated with the VPC and resolvable across the
VPN. The ACM certificate must be issued in the deployment region and cover both
private hostnames through exact names or a valid wildcard. Test from a VPN-connected
device, not only from inside AWS.

## Entra assignment is intentionally required

The deployer sets `appRoleAssignmentRequired=true`. If no user/admin group IDs are
provided, the application is deployed but nobody can sign in until an Entra admin
assigns users or groups to `ClaudeGateway.User` or `ClaudeGateway.Admin`.

The gateway reads the `roles` claim. Group object IDs are deployment inputs used to
create app-role assignments; the policies themselves match the stable role values.

## Entra permissions are operator permissions

Creating the app, service principal, credentials, roles and group assignments
requires an appropriately privileged Entra operator. No Graph or Azure credential
is stored in AWS. End users never need Azure CLI, AWS accounts or AWS credentials.

## Bedrock entitlement is separate from IAM

The ECS role grants only model invocation. Anthropic first-use and AWS Marketplace
requirements must be completed out of band by an account administrator for each
configured model. Do not grant Marketplace subscription permissions to the runtime
task as a workaround.

The deployer resolves every selected `au.anthropic.*` inference profile before
creating the full stack. A failed check means the profile name, region, entitlement
or operator permission needs attention.

## AU routing is enforced in three places

The YAML disables automatic built-in models, the runtime renderer rejects selections
outside its curated AU catalog, and IAM allows foundation-model invocation only when
the request context names an AU inference profile. Keep all three controls when
adding a model.

## Admin model updates create task-definition revisions

The gateway has no dynamic model-catalog endpoint. The admin console registers a new
revision of the existing gateway task definition with only `AVAILABLE_MODELS_RAW`
changed, then performs an ECS rolling deployment. The admin role can pass only the
gateway task/execution roles and update only the gateway service.

A later full `./deploy.sh` run restores the declarative `ENABLED_MODEL_IDS` value.
This is deliberate: source-controlled configuration wins over console drift.

## OIDC secret rotation is a two-system operation

The deployer creates a new Entra credential only after the AWS secret exists, writes
the value directly to Secrets Manager, and restarts ECS. The value is never written
to `.env`. Set `ROTATE_OIDC_SECRET=true` only for deliberate rotation. After a failure
between the two systems, rerun with rotation enabled rather than guessing the value.

## Retained data blocks teardown

`RETAIN_DATA=true` enables RDS deletion protection. CloudFormation stack deletion
will then stop until the setting is changed through a reviewed deployment. See
[teardown](teardown.md).

## Image supply chain and mutable dependencies

The Claude Code binary is pinned and verified using Anthropic's signed manifest and
SHA-256. Container base images and the ADOT sidecar should also be pinned by digest
before treating this as a production supply-chain baseline. ECR scanning is enabled,
but findings still need an owner and patch process.

At this revision, `npm audit` reports one high-severity `brace-expansion` advisory
inside the dependency bundle of the latest `aws-cdk-lib`. It is deploy-time tooling
and does not enter either runtime image. Track the upstream CDK release and upgrade
when its bundle includes the patched dependency; do not suppress the finding as if
it were resolved.

## Cost is not zero while idle

The internal ALB, RDS, interface endpoints and Fargate tasks incur ongoing cost. The
default database size and availability settings suit experiments, not a production
capacity or resilience decision.

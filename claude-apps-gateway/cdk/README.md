# CDK implementation

The CDK stack deploys the gateway and admin console into an existing VPC. Use the repository-level [`deploy.sh`](../deploy.sh) for normal deployments; it gathers these values, builds both images and handles Entra configuration.

## Two-pass lifecycle

On a brand-new stack, pass 1 creates two ECR repositories:

```bash
npx cdk deploy -c imageReady=false -c region=ap-southeast-2
```

Never run pass 1 against a full live stack: its bootstrap template intentionally
contains only ECR and would remove the other resources. `deploy.sh` detects stack
state and runs it only when needed.

After both images exist, pass 2 creates the complete stack. Required context:

| Context | Purpose |
|---|---|
| `publicUrl` | Private HTTPS origin for Claude Apps Gateway |
| `adminPublicUrl` | Private HTTPS origin for the admin console |
| `certArn` | ACM certificate covering both hostnames |
| `zoneId`, `zoneName` | Existing Route 53 private hosted zone |
| `vpcId`, `vpcCidr` | Existing VPC |
| `availabilityZones` | At least two comma-separated AZs |
| `appSubnetIds` | Two private subnets with Entra/NAT egress |
| `dbSubnetIds` | Two isolated database subnets |
| `ingressSecurityGroupId` | Preferred: dedicated AWS Client VPN security group |
| `ingressCidr` | Alternative private-network ingress boundary |
| `imageTag`, `adminImageTag` | Existing immutable ECR image tags |

Optional context:

| Context | Default | Purpose |
|---|---|---|
| `region`, `bedrockRegion` | `ap-southeast-2` | Stack and Bedrock source region |
| `gatewayName` | `claude-gateway` | Resource prefix |
| `appSubnetRouteTableIds` | none | Adds an S3 gateway endpoint to these route tables |
| `createVpcEndpoints` | `true` | Creates seven interface endpoints and an optional S3 endpoint |
| `enabledModelIds` | all curated models | Declarative model baseline |
| `adminRole` | `ClaudeGateway.Admin` | Entra app role authorized for admin APIs |
| `retainData` | `false` | Enables RDS deletion protection, longer backups and snapshots |

At least one of `ingressSecurityGroupId` and `ingressCidr` is required. Supplying the Client VPN security group is safer than allowing the whole VPC CIDR.

## Architecture choices

- Conventional ECS Fargate—not ECS Express Mode.
- One internal IPv4 ALB with hostname-based routing.
- Gateway desired count two; admin desired count one.
- RDS PostgreSQL in explicitly supplied isolated subnets.
- AU-only model catalog with `auto_include_builtin_models: false`.
- Bedrock foundation-model permission conditioned on the AU inference-profile ARN.
- Runtime model-list renderer compiled as a static binary; the gateway runtime remains distroless.
- The admin console registers a new revision of one known ECS task family for model updates.

## Static tests

```bash
npm ci
npm run build
npm test -- --runInBand
go test configure-and-run.go configure-and-run_test.go
```

The tests synthesize CloudFormation locally and assert the private ALB, supplied subnet placement, AU IAM boundary, Client VPN security-group ingress and constrained admin update path.

# CDK implementation

Use repository-level [`deploy.sh`](../deploy.sh). It resolves typed context, owns the two-pass image bootstrap, and coordinates three stacks:

| Stack | Responsibility |
|---|---|
| `ClaudeGatewayNetworkStack` | Independently created/imported VPC, complete subnet tiers, routes, and managed egress |
| `ClaudeGatewayAccessStack` | Task/access SGs, VPC endpoints, Client VPN, private DNS, gateway TLS |
| `ClaudeGatewayStack` | Retained runtime name: ECR, ALB, ECS, RDS, IAM, secrets, records, telemetry |

`lib/deployment-config.ts` validates Express/Advanced invariants before synthesis. Express enforces two AZs, created VPC/subnets/egress/VPN/endpoints, single NAT/association/endpoint placement, one gateway/admin task, and Single-AZ RDS. Advanced validates complete selected-AZ imports and allows whole-family combinations such as imported VPC + created subnets + imported egress.

Created VPCs use public, `PRIVATE_WITH_EGRESS` application, and `PRIVATE_ISOLATED` database subnet groups. ALB and RDS subnet groups span the selected AZs. Express tasks and the Single-AZ database use the first AZ where AWS permits.

The runtime bootstrap pass is deliberately exclusive:

```bash
npx cdk deploy --exclusively ClaudeGatewayStack -c imageReady=false <resolved context>
```

It creates only immutable ECR repositories for the first image build. Normal users should not run it manually.

Security controls include an internal IPv4 ALB, separate task/execution roles, AU inference-profile IAM restrictions, task-SG endpoint access, gateway-only PostgreSQL access, isolated encrypted RDS, Secrets Manager, explicit `linux/amd64` builds, and a pinned ADOT collector.

`aws-cdk-lib` 2.263.0 currently bundles vulnerable `brace-expansion` 5.0.8. A dedicated npm alias supplies 5.0.9, and the postinstall workspace helper replaces only CDK's same-major bundled copy; Jest's older dependency tree is left untouched. Remove the workaround only after a future CDK release makes `npm audit --omit=dev` clean without it.

```bash
npm ci
npm run build
npm test -- --runInBand
go test ./...
```

Jest synthesizes Express create-all, resilient Advanced, fully imported, and mixed whole-family scenarios without AWS writes.

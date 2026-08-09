# Architecture and ownership

## Stack boundary

```mermaid
flowchart LR
  Config["Typed deployment configuration"] --> Network["ClaudeGatewayNetworkStack<br/>VPC · subnets · routes · NAT"]
  Network --> Access["ClaudeGatewayAccessStack<br/>VPN · endpoints · DNS · TLS"]
  Access --> Runtime["ClaudeGatewayStack<br/>ECR · ALB · ECS · RDS · IAM · secrets · telemetry"]
  Entra["Entra OIDC app<br/>journaled external resource"] --> Runtime
```

The stable `ClaudeGatewayStack` name is retained for the runtime. Splitting the network and private-access lifecycle makes partial cleanup deterministic. The network stack can create or reuse the VPC, complete subnet tiers, and managed egress independently; stack-owned routes inside imported route tables are deleted with the stack.

## Express placement

Express creates two public, two private application, and two isolated database subnets. One NAT sits in the first public subnet. ECS tasks, the Client VPN target association, and interface endpoints use the first application subnet. The internal ALB uses both application subnets. RDS uses both database subnets for its DB subnet group but places the default Single-AZ instance in the first AZ.

This is a cost-optimized experiment, not HA. Advanced can select per-AZ NAT, VPN associations, endpoint ENIs, multiple tasks, and Multi-AZ RDS.

## Traffic and trust

```mermaid
flowchart TB
  Client["Claude client"] -->|"mutual-TLS VPN or corporate private access"| ALB["Internal IPv4 ALB"]
  Client -->|"OIDC interaction"| Entra["Microsoft Entra ID"]
  ALB --> Gateway["Gateway Fargate task"]
  ALB --> Admin["Admin Fargate task"]
  Gateway -->|"task role"| Endpoint["Bedrock Runtime interface endpoint"] --> Bedrock["AU inference profiles"]
  Gateway --> RDS["Isolated PostgreSQL"]
  Gateway --> Secrets["Secrets Manager"]
  Gateway --> ADOT["Pinned ADOT sidecar"] --> CloudWatch["CloudWatch metrics/logs"]
  Admin -->|"authorized model/spend administration"| Gateway
```

The ALB accepts HTTPS only from the selected private-access security group/CIDR and the admin backend. Endpoint security groups accept HTTPS from the gateway/admin task security groups. RDS accepts PostgreSQL only from gateway tasks. Task and execution roles are separate; only the gateway task role invokes Bedrock.

## Resource-family rule

Advanced ownership decisions apply to complete families:

| Family | Create | Import |
|---|---|---|
| VPC | Dedicated VPC | One compatible existing VPC |
| Subnet tiers | Every selected-AZ public/app/database member and route table | Every selected-AZ public/app/database member and route table |
| Egress | Single/per-AZ NAT and owned routes | Complete compatible NAT, transit, ENI, or instance egress family |
| VPN | Endpoint, SG, all selected target associations, generated mTLS | Complete existing private-access boundary |
| Endpoints | Bedrock Runtime and all supporting AWS endpoints | Complete required endpoint set |
| DNS | Dedicated private hosted zone | Complete existing private zone; only new records/association are owned |
| Certificate | ACM DNS-validated or private imported certificate | One matching issued ACM certificate |

No family combines imported and created members. Advanced may combine whole families—for example imported VPC + created subnet tiers + imported NAT. A child inside an imported parent, such as a created route, DNS alias, or missing Entra role assignment, is separately journaled and removed without deleting the parent.

## Ownership schema

`.deployment-state.json` schema v2 records:

```json
{
  "family": "vpc",
  "resource_type": "AWS::EC2::VPC",
  "physical_id": "vpc-...",
  "origin": "created_by_deployment",
  "owner": "cloudformation:ClaudeGatewayNetworkStack",
  "status": "CREATE_COMPLETE",
  "cleanup_action": "cloudformation_delete_stack:ClaudeGatewayNetworkStack"
}
```

The only origins are `created_by_deployment`, `imported_reused`, and `created_outside_gateway_stack`. Cleanup acts on ownership and cleanup action, never on the presence of an ID in `.env`.

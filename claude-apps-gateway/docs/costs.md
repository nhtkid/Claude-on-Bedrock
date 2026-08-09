# Cost and resilience choices

Express reduces duplication but is not free while idle. Review current AWS pricing for your account and Region before deployment: [NAT Gateway](https://aws.amazon.com/vpc/pricing/), [Client VPN](https://aws.amazon.com/vpn/pricing/), [PrivateLink/interface endpoints](https://aws.amazon.com/privatelink/pricing/), [Fargate](https://aws.amazon.com/fargate/pricing/), [Application Load Balancer](https://aws.amazon.com/elasticloadbalancing/pricing/), and [RDS](https://aws.amazon.com/rds/postgresql/pricing/).

| Choice | Express | Additional Advanced cost driver |
|---|---|---|
| NAT Gateway | 1 | Each additional NAT has hourly/data processing charges |
| Client VPN | 1 target association | Each additional association has hourly charges; connections are separate |
| Interface endpoints | 1 endpoint ENI per service | Per-AZ placement adds an ENI/hour per service/AZ |
| Gateway/admin | 1 task each | Every additional running Fargate task adds compute cost |
| RDS | Single-AZ micro | Multi-AZ adds a standby and associated storage/I/O cost |
| ALB | Always two AZ subnets | Required baseline; ALB hourly/LCU charges remain |

The second Express AZ mostly contains subnet/route-table skeleton resources, which themselves do not carry the same hourly cost as duplicated NAT, endpoint ENIs, VPN associations, tasks, or Multi-AZ RDS.

Always run `./destroy.sh --all-created --dry-run`, then `./destroy.sh --all-created` when the experiment is finished.

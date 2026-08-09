# Private connectivity and DNS

Claude Apps Gateway rejects a public gateway address during login. Both repository hostnames must resolve to the internal ALB’s private IPv4 addresses from managed devices.

## Supported private paths

- AWS Client VPN associated with the target VPC.
- A corporate VPN reaching the VPC through Transit Gateway or Site-to-Site VPN.
- Direct Connect or an equivalent routed corporate network.
- A managed desktop located inside the VPC.

Express creates the AWS Client VPN path automatically. Advanced can create it or
import one of the other complete private-access families above.

## AWS Client VPN source addresses

VPC-associated AWS Client VPN applies source NAT to IPv4 traffic. The ALB sees the Client VPN association ENI/security group rather than the `10.x` client pool address.

Preferred rule:

```text
ALB security group: inbound TCP/443 from the dedicated Client VPN security group
```

Created mode wires this rule automatically. Imported mode accepts that
security-group ID as `CLIENT_VPN_SECURITY_GROUP_ID`. Use `INGRESS_CIDR` only for
a path whose arrival CIDR is known and stable.

## Private DNS

Recommended arrangement:

1. Associate the private hosted zone with the gateway VPC.
2. Create aliases for the gateway and admin hostnames to the internal ALB.
3. Use the VPC DNS resolver through the associated Client VPN network path.
4. Ensure split-tunnel routes and authorization rules include the resolver and ALB destination.

For corporate DNS, use Route 53 Resolver inbound endpoints and conditional forwarding rather than forwarding queries directly to an arbitrary VPC `+2` address from another network.

## Validation order

From a managed device connected to the private network:

```bash
dig +short gateway.internal.example.com
dig +short gateway-admin.internal.example.com
curl -fsS https://gateway.internal.example.com/.well-known/oauth-authorization-server
curl -fsS https://gateway-admin.internal.example.com/healthz
```

Both DNS answers must be private IPv4 addresses. Repeat while disconnected and confirm the services are unreachable.

If TLS connects but streaming stalls, test path MTU. The AWS sample validated `tun-mtu 1300` and `mssfix 1200` for one Client VPN path; treat those as troubleshooting values, not universal defaults.

References: [AWS Client VPN architecture](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/what-is.html), [Client VPN security groups](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/how-it-works.html), [Route 53 Resolver](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resolver-overview-DSN-queries-to-vpc.html).

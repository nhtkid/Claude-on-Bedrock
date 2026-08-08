# Optional AWS Client VPN prerequisite

This repository assumes private connectivity already exists. The following is the recommended companion design when AWS Client VPN is required.

## Components

- A non-overlapping Client VPN CIDR (`/22` or larger).
- An ACM server certificate for the Client VPN endpoint.
- A dedicated Microsoft Entra enterprise application using SAML federation.
- One dedicated Client VPN security group.
- One target-network association for an initial cost-conscious pilot, then a second Availability Zone before HA validation.
- Split-tunnel routes and authorization rules limited to the gateway VPC/private destinations.
- CloudWatch Client VPN connection logging.
- Reachable private DNS, normally the VPC resolver for a same-VPC Client VPN design.
- A managed IPv4 egress route from each application subnet to Microsoft Entra,
  normally through a NAT gateway, Transit Gateway, or approved egress appliance.
- A Route 53 private hosted zone associated with the VPC and an issued ACM
  certificate covering the planned gateway and admin hostnames.

The Client VPN SAML application is separate from the gateway OIDC application:

| Application | Protocol | Purpose |
|---|---|---|
| AWS Client VPN | SAML 2.0 | Establish the private network path |
| Claude Apps Gateway | OIDC | Authenticate users and deliver gateway/app-role policy |

## Outputs needed by this repository

After the VPN/network prerequisite is working, record:

- VPC ID and primary CIDR.
- Two application subnet IDs and their Availability Zones.
- Two isolated database subnet IDs.
- Application subnet route-table IDs if this stack will create the S3 gateway endpoint.
- The dedicated Client VPN security-group ID.
- Private hosted-zone ID/name and two internal hostnames.
- ACM certificate ARN covering both hostnames.

The VPN server certificate and gateway certificate are separate concerns. A
certificate issued only for `vpn.example.com` does not cover
`gateway.internal.example.com` or `admin.internal.example.com`. Public ACM
certificates for private service names still require proof of control through
the authoritative public DNS domain; complete that validation before running
the gateway deployer.

The deployer can detect and offer the VPC, `Tier=application`/`Tier=database`
subnets, and Client VPN security group as defaults. It deliberately does not
create or delete these prerequisite resources.

## Required validation

Before deploying the gateway:

1. Connect a managed test device with Entra SAML.
2. Resolve a temporary private hosted-zone record.
3. Reach a temporary HTTPS endpoint in the application subnets.
4. Disconnect and confirm both DNS/service access fail.
5. Confirm Client VPN connection logs and VPC Flow Logs identify the expected path.
6. Confirm the client’s home LAN, Client VPN CIDR and VPC CIDR do not overlap.

Do not copy the first AWS sample’s generated shared mutual-TLS client certificate into a corporate deployment. Entra SAML, per-user assignment, logging and controlled authorization rules provide a stronger operational prerequisite.

References: [AWS Client VPN federated authentication](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/federated-authentication.html), [create a Client VPN endpoint](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/cvpn-working-endpoint-create.html), [authorization rules](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/cvpn-working-rules.html).

# Private access and AWS Client VPN

## Express mutual TLS

Express generates a dedicated Client VPN CA, server certificate, and client certificate after final confirmation. It imports only the required certificate material into ACM, enables split tunnelling and CloudWatch connection logging, creates one application-subnet target association, and exports:

```text
.vpn/<deployment-id>/claude-gateway.ovpn
```

Import that profile into AWS VPN Client or a compatible OpenVPN client. It includes a private client key, so keep it private. The deployer also saves the ready profile in a deployment-owned Secrets Manager secret for recovery. `destroy.sh --all-created` deletes the secret and local key material.

Created endpoints advertise the VPC resolver address (VPC network base plus two), allowing VPN clients to resolve the private Route 53 gateway and admin records.

The VPN certificate authenticates network access only. Microsoft Entra OIDC still authenticates every gateway user; users do not need AWS accounts.

## Advanced placement

Advanced created VPN mode can associate one application subnet or all selected application subnets. More associations improve target-network availability but incur separate Client VPN association charges. All associations in the family share one owner; mixed imported/created associations are rejected.

Advanced can instead import a complete compatible Client VPN/private-access family and its security group. The wizard verifies the endpoint VPC and confirms that the selected application subnet set has the requested single/per-AZ target associations. Imported resources are never deleted. If the deployer is creating new subnet tiers, it creates the VPN family too rather than combining an imported endpoint with deployer-created associations.

## Corporate Entra/SAML alternative

For enterprise private access, use a separately governed AWS Client VPN endpoint with Microsoft Entra SAML federation, per-user/group assignment, connection logging, authorization rules, certificate lifecycle, and network-team ownership. Import that complete VPN/security-group family into this deployer.

The applications remain distinct:

| Application | Protocol | Purpose |
|---|---|---|
| Corporate AWS Client VPN | SAML 2.0 | Establish private network access |
| Claude Apps Gateway | OIDC | Authenticate users and carry gateway app roles |

See [AWS Client VPN mutual authentication](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/mutual.html) and [federated authentication](https://docs.aws.amazon.com/vpn/latest/clientvpn-admin/federated-authentication.html).

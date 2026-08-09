# Certificates and DNS

The gateway/admin TLS certificate and Client VPN certificates serve different trust purposes and are never reused.

## Browser-trusted ACM certificate (default)

Choose a public Route 53 zone you control. CDK requests an ACM certificate for the private gateway/admin hostnames and creates DNS validation records in the public zone. The application records themselves are aliases in a private hosted zone and the ALB remains internal.

Public certificate issuance cannot be automated without control of suitable public DNS. If the public zone is held in another account or registrar, use the import path after completing validation there.

## Existing issued certificate

Advanced/import deployments may supply an `ISSUED` ACM certificate in `ap-southeast-2`. The wizard verifies exact names and single-label wildcards against both hostnames. Imported certificates are recorded as `imported_reused` and retained during cleanup.

## No-domain private experiment

The deployer generates a dedicated private gateway CA and server certificate after final confirmation, imports the certificate into ACM, and prints the leaf SHA-256 fingerprint. Confirm that fingerprint during Claude's first login. The private admin UI shows a browser warning until you explicitly trust that generated gateway CA.

The local CA certificate is `.vpn/<deployment-id>/gateway-tls/gateway-ca.crt`. Its private key remains local and is never the Client VPN CA. On a rerun, the deployer reuses only an ACM certificate tagged for the same deployment and verifies its fingerprint instead of generating mismatched trust material.

This is for experiments. It is not browser-trusted and does not replace enterprise PKI. Cleanup deletes the imported ACM certificate and destroys the local CA/private key instead of archiving it.

## Private DNS

Created mode associates a dedicated private hosted zone with the VPC. Imported mode validates the existing association. If Advanced creates a new VPC but imports a private zone, the exact new association is journaled as `created_outside_gateway_stack` and removed before the VPC stack.

Gateway/admin aliases are stack-owned children. Deleting them never deletes an imported zone.

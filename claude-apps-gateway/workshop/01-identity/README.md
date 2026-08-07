# Module 1: Microsoft Entra identity

## What it does

The gateway—not each developer—has AWS credentials. A developer runs
`claude /login`, follows the private device-flow URL, and authenticates to the
dedicated single-tenant Entra application. The gateway then issues its own
short-lived session token.

The deployer creates two Entra app roles:

- `ClaudeGateway.User` permits normal gateway use.
- `ClaudeGateway.Admin` permits gateway admin APIs and the private admin console.

Assignment is required on the enterprise application. Unassigned users cannot
authenticate. The gateway reads the token's `roles` claim:

```yaml
oidc:
  issuer: https://login.microsoftonline.com/<tenant-id>/v2.0
  client_id: <application-client-id>
  client_secret: ${OIDC_CLIENT_SECRET}
  allowed_email_domains: [example.com]
  email_claim: [email, preferred_username]
  groups_claim: roles

session:
  jwt_secret: ${GATEWAY_JWT_SECRET}
  ttl_hours: 1
```

The operator's Azure CLI session is used only during deployment. End users do not
need Azure CLI, AWS accounts, AWS IAM Identity Center assignments or AWS credentials.

## Verify

From a VPN-connected device:

1. Run `claude /login` and complete Entra sign-in as an assigned user.
2. Confirm an unassigned user is rejected.
3. Remove the assignment and verify access stops after the gateway session/refresh
   window.
4. Confirm gateway audit logs identify the Entra subject and email.

Keep the Client VPN SAML enterprise app separate from this OIDC app: the first
establishes network access; the second authorizes Claude Gateway use.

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
  allowed_groups:
    - ClaudeGateway.User
    - ClaudeGateway.Admin

session:
  jwt_secret: ${GATEWAY_JWT_SECRET}
  ttl_hours: 1
```

`groups_claim` tells the gateway which ID-token claim contains authorization
membership. Its default, `groups`, expects the values emitted by an Entra group
claim, which are normally security-group object IDs. This deployment instead
sets `groups_claim: roles`, so `allowed_groups` contains the exact, case-sensitive
**Value** strings of the Entra app roles—not their display names or GUIDs.

The Entra security groups remain the membership containers: assign each group to
the corresponding app role on the enterprise application. App-role values keep
the gateway policy application-specific and stable, and avoid relying on Entra's
group-claim token limits. Use the tenant-specific v2 issuer shown above; do not
replace `<tenant-id>` with `common`, `organizations`, the domain name, or the
application client ID.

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

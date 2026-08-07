# Module 5: Admin console and spend controls

## What it does

The private admin console exposes the gateway's spend dashboard, limit management,
audit history and curated AU model selector. It uses the administrator's own gateway
device-flow token—there is no shared static admin API key.

```yaml
admin:
  admin_groups: ["${GATEWAY_ADMIN_ROLE}"]
  blocked_message: "Contact your Claude Gateway administrator to request a higher limit."
```

The gateway checks `ClaudeGateway.Admin` on every admin API call and records the
administrator's OIDC subject. A normal user may reach the private hostname but
cannot perform an admin action.

Spend limits can be organization-wide or scoped to a user/app-role group and use
daily, weekly or monthly periods. They are enforcement circuit breakers based on
gateway token accounting, not an AWS invoice or budget forecast.

The model selector is a separate AWS control: it registers a new revision of the
gateway task definition containing only the selected subset of the curated AU
catalog, then rolls the gateway ECS service. A full repository deployment restores
`ENABLED_MODEL_IDS` as the declarative baseline.

## Verify

1. Sign in to the admin hostname as a `ClaudeGateway.Admin` assignee.
2. Confirm a `ClaudeGateway.User`-only assignee is denied.
3. Create a small/zero test limit, invoke Claude and confirm the expected block.
4. Remove the test limit and confirm inference resumes.
5. Change the model selection, wait for the ECS rollout, and inspect the structured
   admin audit event.
6. Run a full redeploy and confirm the declared baseline is restored.

Spend and audit data live in PostgreSQL. Set `RETAIN_DATA=true` only after deciding
the required backup, deletion-protection and teardown policy.

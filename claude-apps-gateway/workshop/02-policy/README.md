# Module 2: Managed policy

## What it does

The gateway sends managed Claude settings at sign-in and enforces the model
allowlist again on the server. A modified client therefore cannot invoke a model
that the operator did not expose.

The base policy is generated from `ENABLED_MODEL_IDS`:

```yaml
auto_include_builtin_models: false
managed:
  policies:
    - match: {}
      cli:
        availableModels: [claude-sonnet-5, claude-haiku-4-5]
        enforceAvailableModels: true
```

`auto_include_builtin_models: false` is important: a new built-in/global model
cannot appear implicitly. Every model must also exist in the explicit AU catalog
and be allowed by the ECS task role.

For app-role-specific controls, place specific matches before the catch-all. Entra
role values are the group identifiers because `groups_claim: roles` is configured:

```yaml
managed:
  policies:
    - match: { groups: [ClaudeGateway.User] }
      cli:
        availableModels: [claude-haiku-4-5]
        enforceAvailableModels: true
        permissions:
          deny: [WebFetch, WebSearch]
    - match: {}
      cli:
        availableModels: [claude-haiku-4-5]
        enforceAvailableModels: true
```

Policies are evaluated top to bottom. Review client-side hooks and tool permissions
carefully because they affect managed developer devices.

## Verify

1. Sign in and confirm only the expected models appear.
2. Send a request naming a model outside the policy and expect rejection.
3. Apply a role-specific restriction and verify the correct assigned user receives it.
4. Check that a full `./deploy.sh` restores the declarative model baseline after an
   admin-console model change.

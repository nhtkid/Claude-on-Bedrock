# Module 3: Telemetry

## What it does

The gateway relays OTLP metrics to an ADOT collector sidecar in the same Fargate
task. ADOT authenticates to CloudWatch with the gateway task role, so there is no
telemetry API key to distribute or rotate.

```yaml
telemetry:
  forward_to:
    - url: http://localhost:4318
      metrics: true
```

The task sets `CLAUDE_GATEWAY_ALLOW_LOOPBACK=1` only because this destination is its
co-located collector. Logs and traces remain disabled: they can contain commands,
paths, tool inputs or other sensitive content.

Gateway sessions let telemetry carry per-user identity such as OIDC subject/email.
Optional policy-specific `OTEL_RESOURCE_ATTRIBUTES` can add team, department or
cost-centre labels:

```yaml
managed:
  policies:
    - match: { groups: [ClaudeGateway.User] }
      cli:
        env:
          OTEL_RESOURCE_ATTRIBUTES: "team.id=pilot,department=engineering"
```

## Verify

1. Confirm both gateway and `otel-collector` containers are present in each task.
2. Run an authenticated Claude request.
3. Confirm the gateway reports telemetry forwarding without errors.
4. Confirm CloudWatch receives token/request metrics with expected identity labels.
5. Confirm no prompt body, command or tool input is captured by the metrics-only setup.

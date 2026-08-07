# Module 4: Amazon Bedrock routing

## What it does

Claude clients send Anthropic Messages API requests to the private gateway. The
gateway translates and invokes Amazon Bedrock with its ECS task role. Developers
receive no AWS credentials.

This distribution deliberately uses one Bedrock upstream and explicit Australian
geography inference profiles:

```yaml
upstreams:
  - provider: bedrock
    region: ap-southeast-2
    auth: {}

auto_include_builtin_models: false
models:
  - id: claude-haiku-4-5
    label: Claude Haiku 4.5
    upstream_model:
      bedrock: au.anthropic.claude-haiku-4-5-20251001-v1:0
```

`auth: {}` selects the ECS task role. IAM permits only AU inference-profile ARNs
and the underlying Anthropic foundation models when the request context names an
AU profile. The deployer also resolves every selected profile before the full stack
is created.

## Verify

1. Invoke each enabled gateway model through a signed-in Claude client.
2. Confirm the Bedrock inference-profile ID in CloudTrail/metrics is `au.anthropic.*`.
3. Request a model outside the explicit catalog and expect rejection.
4. Confirm the gateway task has no static AWS access keys.
5. Confirm Bedrock traffic uses the runtime VPC endpoint when endpoints are enabled.

Multi-region/global routing and non-Bedrock providers are intentionally outside this
repository's baseline. Add them only through a reviewed architecture change because
they alter the data-residency and IAM boundaries.

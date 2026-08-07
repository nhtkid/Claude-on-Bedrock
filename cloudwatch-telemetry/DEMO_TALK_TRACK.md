# CloudWatch telemetry demo talk track

## AWS portal walkthrough

1. Select **Sydney (`ap-southeast-2`)**.
2. Open **CloudWatch > Dashboards > ClaudeDesktopTelemetryDemo**.
3. Show **Tokens and estimated cost by device user**. Explain that Cowork API
   request events include input, output, cache, model, and estimated cost fields.
4. Show **Potential prompt-attack review queue**. The visible example is synthetic
   and demonstrates how prompt text can be correlated with a session and device.
5. Show **Recent Claude activity** to connect Cowork events and Claude Code metrics.
6. Open **CloudWatch > Logs > Log groups > /aws/lambda/claude-otel-demo**, then
   **Logs Insights > Queries** to show the three saved `Claude Desktop/...` queries.
7. Optionally show **API Gateway > APIs > ClaudeDesktopTelemetryDemo > Stages >
   demo** and explain that ingestion requires an API key plus bearer token and is
   throttled.

## Key messages

- One `otlpEndpoint` covers the Cowork and embedded Claude Code tabs.
- Cowork exports prompts, API requests, tools, tokens, errors, and estimated cost.
- Claude Code exports token/cost metrics and activity events; prompt text is off by
  default and should only be enabled with an explicit privacy decision.
- In Bedrock 3P mode, the built-in identity is a random per-device/per-OS-user ID.
  Named Entra identity is deliberately skipped in this demo because it requires
  per-user dynamic enrichment or a collector-side identity mapping.
- OTel cost is operational and approximate. AWS CUR 2.0 remains the authoritative
  source for billed Bedrock cost and later per-principal reconciliation.
- Prompt matching is a review signal, not proof of malicious intent. Prevention is
  handled separately by the configured Bedrock Guardrail.
- Prompt and tool data can be sensitive. This demo uses seven-day log retention and
  should be removed or hardened after recording.

## Demo limitation

The backend is deployed and seeded with clearly synthetic events. The shared
Intune group was not updated with ingestion secrets. Apply the supplemental policy
only to the intended demo device, then fully quit and reopen Claude Desktop before
generating a real session.

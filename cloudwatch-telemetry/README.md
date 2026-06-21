# Claude Desktop telemetry demo

This demo receives Claude Desktop OTLP/HTTP JSON through an API Gateway REST API
and writes flattened Cowork and Claude Code telemetry into the Lambda log group
`/aws/lambda/claude-otel-demo`.

The API requires both an API key and a bearer token, is throttled by a usage plan,
and can invoke only the dedicated Lambda. For production, use an OpenTelemetry
Collector behind private networking or an enterprise API gateway.

Claude Desktop settings:

```text
otlpEndpoint = https://<api-id>.execute-api.ap-southeast-2.amazonaws.com/demo
otlpProtocol = http/json
otlpHeaders = {"Authorization":"Bearer <demo-token>","x-api-key":"<demo-api-key>"}
otlpResourceAttributes = {"deployment.environment":"demo","cloud.provider":"aws"}
```

The bearer token is deployment-specific and must not be committed to this repo.
The deployed CloudWatch log group has seven-day retention because prompt and tool
events may contain sensitive information.

`Deploy-Intune-DemoPolicy.ps1` can render the supplemental policy from
`Apply-Claude-Otel-Demo.template.ps1` with credentials retrieved from SSM
Parameter Store. It intentionally requires an explicit administrator deployment;
the repository keeps placeholders and contains no rendered credentials. Fully
quit and reopen Claude Desktop after applying the settings to a demo device.

AWS console locations:

- CloudWatch > Dashboards > `ClaudeDesktopTelemetryDemo`
- CloudWatch > Logs > Log groups > `/aws/lambda/claude-otel-demo`
- CloudWatch > Logs Insights > Queries > `Claude Desktop/...`

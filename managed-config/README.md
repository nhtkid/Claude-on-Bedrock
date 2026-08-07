# Claude Desktop Bedrock Managed Configuration

Review files:

- `Claude-Bedrock-Example.mobileconfig` for macOS MDM.
- `Claude-Bedrock-Example.reg` for Windows policy.

## Selected Settings

Connection:

- Provider: `bedrock`
- Credential kind: `interactive`
- Bedrock region: `ap-southeast-2`
- AWS SSO start URL: `https://d-xxxxxxxxxx.awsapps.com/start`
- AWS SSO region: `ap-southeast-2`
- AWS account ID: `123456789012`
- AWS SSO role / permission set: `BedrockClaudeSonnetUser`
- Bedrock base URL: unset, so Claude uses the public regional Bedrock endpoint derived from `ap-southeast-2`.
- Windows policy sends `inferenceCustomHeaders` with guardrail `abcdefghijkl`, version `1`.

Models:

- Model discovery disabled.
- Model picker exposes only `au.anthropic.claude-sonnet-4-6`.
- Display label: `Claude Sonnet 4.6 (Bedrock AU)`.

Workspace:

- Cowork tab enabled.
- Claude Code tab enabled.
- Anthropic sign-in/deployment chooser hidden.
- Auto mode disabled.
- Built-in WebSearch disabled.
- Sandbox egress allowlist unset. This means the configured inference endpoint remains implicitly allowed; broader sandbox network access is not opened by this profile.

Connectors and extensions:

- User-added local MCP servers disabled.
- Desktop extensions disabled.
- Signed extensions required if extensions are enabled later.
- Managed Microsoft 365 local connector configured with tenant `00000000-0000-4000-8000-000000000000` and client `00000000-0000-4000-8000-000000000201`.
- Connector scopes include Outlook mail/calendar, OneDrive/SharePoint files, Teams chat/channel messages, online meetings, and meeting transcripts.
- Connector tool policy pre-approves all currently exposed Microsoft 365 tools.

Telemetry and updates:

- Deployment UUID: `00000000-0000-4000-8000-000000000501`
- Essential telemetry remains enabled.
- Nonessential telemetry disabled.
- Nonessential services disabled.
- Auto-updates enabled with 24-hour enforcement.

Usage limits:

- 200,000 tokens per device per 24-hour window.

Banner:

- `Claude via Amazon Bedrock - managed by Example Corp`

## Notes

- Per Claude's configuration reference, booleans, integers, arrays, and objects are written as strings.
- JSON settings are encoded as JSON strings, not native plist arrays or registry subkeys.
- The current Intune Windows policy includes the guardrail headers; the macOS profile has not yet been updated with them.
- These files are for review first. Prefer exporting from Claude Desktop's in-app configuration window after testing if you want vendor-generated packaging artifacts.

# Architecture walkthrough

These modules explain the deployed Entra/AWS design one capability at a time. They
are a walkthrough of this repository—not separate deployment tracks.

| Module | Capability |
|---|---|
| [01 — Identity](01-identity/README.md) | Entra OIDC and app-role authorization |
| [02 — Policy](02-policy/README.md) | Model and managed-settings enforcement |
| [03 — Telemetry](03-telemetry/README.md) | Per-user metrics through ADOT/CloudWatch |
| [04 — Routing](04-routing/README.md) | AU Bedrock inference through the ECS task role |
| [05 — Spend controls](05-spend-caps/README.md) | OIDC-authorized admin console and spend limits |

Start with a deployed test environment and a device connected to its private
network. The expected result sections are acceptance criteria until the first live
deployment is recorded; they are not claims about your environment.

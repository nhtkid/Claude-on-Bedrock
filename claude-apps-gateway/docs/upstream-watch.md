# Upstream maintenance

This adaptation pins `CLAUDE_VERSION` in [`.env.example`](../.env.example). The
gateway schema and behaviour are bundled with that binary, while the infrastructure
and admin console are adapted from the AWS Samples commits recorded in
[`UPSTREAM.md`](../UPSTREAM.md).

Before changing the pin:

1. Read every gateway, Bedrock, OIDC, managed-settings and telemetry change after
   the current version in Anthropic's Claude Code changelog.
2. Compare the current gateway configuration/deployment documentation with
   `cdk/gateway.yaml.template` and `cdk/configure-and-run.go`.
3. Verify Anthropic's signing key fingerprint and release-manifest layout have not
   changed.
4. Confirm every configured AU inference profile in the target AWS account/region.
5. Build both images, scan them, deploy to a disposable environment and run the
   end-to-end checklist in [`deployment.md`](deployment.md).
6. Update the pin, tests and this repository's compatibility notes together.

When importing upstream AWS changes, use a normal commit rather than copying over
the whole directory. Preserve the existing-VPC contract, Entra-only identity model,
AU model controls, opaque admin sessions and licences. Record the new source commit
and the files or concepts adopted in `UPSTREAM.md`.

The local static checks are:

```bash
cd cdk
npm ci
npm run build
npm test -- --runInBand
go test configure-and-run.go configure-and-run_test.go
cd ..
bash test/stamp-config.test.sh

cd admin-console
python3.12 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
PYTHONPATH=. .venv/bin/pytest -q tests
```

Static success does not establish service compatibility. A version bump is complete
only after Entra login, Bedrock streaming, spend enforcement, model rollout/rollback,
telemetry and redeployment work in the live private environment.

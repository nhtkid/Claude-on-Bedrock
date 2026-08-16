#!/usr/bin/env bash
# Self-contained tests for the Entra-focused gateway config stamper.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="${REPO_ROOT}/cdk/scripts/stamp-config.sh"
TEMPLATE="${REPO_ROOT}/cdk/gateway.yaml.template"
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  ok   - %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL - %s\n' "$1"; }

TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TEMP_DIR}"' EXIT
OUTPUT="${TEMP_DIR}/gateway.yaml"

printf 'stamp-config.test.sh\n'
if PUBLIC_URL=https://gateway.internal.example.com \
  AWS_REGION=ap-southeast-2 \
  OIDC_ISSUER=https://login.microsoftonline.com/00000000-0000-0000-0000-000000000000/v2.0 \
  OIDC_CLIENT_ID=11111111-1111-1111-1111-111111111111 \
  ALLOWED_EMAIL_DOMAINS=example.com \
  TEMPLATE="${TEMPLATE}" OUT="${OUTPUT}" "${STAMP}" >/dev/null 2>&1; then
  pass 'Entra configuration stamps successfully'
else
  fail 'Entra configuration stamps successfully'
fi

if grep -q '@@' "${OUTPUT}"; then fail 'all build-time placeholders are resolved';
else pass 'all build-time placeholders are resolved'; fi

if [[ "$(grep -c '__AVAILABLE_MODELS__' "${OUTPUT}")" -eq 1 ]]; then
  pass 'one runtime model-list marker remains'
else
  fail 'one runtime model-list marker remains'
fi

if python3 - "${OUTPUT}" <<'PY' 2>/dev/null
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
assert d["oidc"]["groups_claim"] == "roles"
assert d["oidc"]["allowed_groups"] == ["ClaudeGateway.User", "ClaudeGateway.Admin"]
assert d["oidc"]["email_claim"] == ["email", "preferred_username"]
assert d["admin"]["admin_groups"] == ["${GATEWAY_ADMIN_ROLE}"]
assert d["auto_include_builtin_models"] is False
profiles = [m["upstream_model"]["bedrock"] for m in d["models"]]
assert profiles and all(p.startswith("au.anthropic.") for p in profiles)
PY
then
  pass 'output is valid Entra/AU gateway YAML'
else
  fail 'output is valid Entra/AU gateway YAML'
fi

if PUBLIC_URL=https://gateway.internal.example.com AWS_REGION=ap-southeast-2 \
  OIDC_CLIENT_ID=abc ALLOWED_EMAIL_DOMAINS=example.com \
  TEMPLATE="${TEMPLATE}" OUT="${TEMP_DIR}/missing.yaml" "${STAMP}" >/dev/null 2>&1; then
  fail 'missing OIDC issuer fails loudly'
else
  pass 'missing OIDC issuer fails loudly'
fi

if PUBLIC_URL=https://gateway.internal.example.com AWS_REGION=ap-southeast-2 \
  OIDC_ISSUER=https://login.microsoftonline.com/tenant/v2.0 OIDC_CLIENT_ID=abc \
  ALLOWED_EMAIL_DOMAINS='example.com, ] bad: true' \
  TEMPLATE="${TEMPLATE}" OUT="${TEMP_DIR}/unsafe.yaml" "${STAMP}" >/dev/null 2>&1; then
  fail 'unsafe email-domain input is rejected'
else
  pass 'unsafe email-domain input is rejected'
fi

printf '\nstamp-config.test.sh: %s passed, %s failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]

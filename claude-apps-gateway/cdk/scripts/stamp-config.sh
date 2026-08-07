#!/usr/bin/env bash
# stamp-config.sh — produce gateway.yaml from gateway.yaml.template by substituting
# the build-time @@TOKEN@@ placeholders with real literal deploy values.
#
# deploy.sh calls this before `docker build` so the stamped gateway.yaml is copied
# into the image (baked
# config: one image per environment, secrets stay as ${VAR} for boot-time env expansion).
#
# It substitutes ONLY the @@TOKEN@@ placeholders. The gateway's own ${VAR} runtime
# expansions (secrets + deploy-created DB facts) are left untouched on purpose.
#
# Inputs (env vars, all required unless noted):
#   PUBLIC_URL             externally visible https origin (the internal ALB name)
#   AWS_REGION             Bedrock endpoint region
#   OIDC_ISSUER            OIDC discovery base
#   OIDC_CLIENT_ID         OAuth client id
#   ALLOWED_EMAIL_DOMAINS  comma-separated, e.g. "example.com,corp.example.com"
#   DB_NAME                Postgres database name (default: claude_gateway)
#   TEMPLATE               input template path  (default: ./gateway.yaml.template)
#   OUT                    output config path    (default: ./gateway.yaml)
#
# Usage:
#   PUBLIC_URL=https://claude-gateway.example.com AWS_REGION=ap-southeast-2 \
#   OIDC_ISSUER=https://login.microsoftonline.com/TENANT/v2.0 OIDC_CLIENT_ID=APP_ID \
#   ALLOWED_EMAIL_DOMAINS=example.com ./stamp-config.sh

set -euo pipefail

TEMPLATE="${TEMPLATE:-./gateway.yaml.template}"
OUT="${OUT:-./gateway.yaml}"
DB_NAME="${DB_NAME:-claude_gateway}"

die() { echo "stamp-config: ERROR: $*" >&2; exit 1; }

[[ -f "${TEMPLATE}" ]] || die "template not found: ${TEMPLATE}"

# Required, no defaults — fail loudly rather than bake an empty value into the image.
: "${PUBLIC_URL:?set PUBLIC_URL (the internal ALB https origin)}"
: "${AWS_REGION:?set AWS_REGION (Bedrock endpoint region)}"
: "${OIDC_ISSUER:?set OIDC_ISSUER (OIDC discovery base)}"
: "${OIDC_CLIENT_ID:?set OIDC_CLIENT_ID (OAuth client id)}"
: "${ALLOWED_EMAIL_DOMAINS:?set ALLOWED_EMAIL_DOMAINS (comma-separated)}"

# Render a quoted YAML flow sequence and reject characters that could alter the
# config structure. Email domains are DNS names, not arbitrary YAML fragments.
domains_yaml=""
IFS=',' read -r -a domains <<< "${ALLOWED_EMAIL_DOMAINS}"
[[ "${#domains[@]}" -gt 0 ]] || die "ALLOWED_EMAIL_DOMAINS cannot be empty"
for domain in "${domains[@]}"; do
  domain="$(printf '%s' "${domain}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [[ "${domain}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
    || die "invalid email domain: ${domain}"
  [[ "${domain}" == *.* && "${domain}" != *..* ]] || die "invalid email domain: ${domain}"
  if [[ -n "${domains_yaml}" ]]; then domains_yaml+=", "; fi
  domains_yaml+="\"${domain}\""
done

# Substitute with awk using literal string replacement (no regex interpretation of
# the values — URLs/issuers contain '/', '.', etc. that would break sed s///).
subst() {
  awk -v k="$1" -v v="$2" '
    { while ((i = index($0, k)) > 0) {
        $0 = substr($0, 1, i-1) v substr($0, i+length(k))
      }
      print }
  '
}

tmp="$(mktemp "${OUT}.XXXXXX")"
# Clean the temp file on any failure so we never leave a half-stamped artifact.
trap 'rm -f "${tmp}"' EXIT INT TERM

subst '@@PUBLIC_URL@@'            "${PUBLIC_URL}"            < "${TEMPLATE}" \
  | subst '@@AWS_REGION@@'            "${AWS_REGION}" \
  | subst '@@OIDC_ISSUER@@'           "${OIDC_ISSUER}" \
  | subst '@@OIDC_CLIENT_ID@@'        "${OIDC_CLIENT_ID}" \
  | subst '@@ALLOWED_EMAIL_DOMAINS@@' "${domains_yaml}" \
  | subst '@@DB_NAME@@'               "${DB_NAME}" \
  > "${tmp}"

# Guard: refuse to emit a config that still has an unstamped @@...@@ placeholder —
# that would bake a literal placeholder into the image. (The runtime ${VAR}
# expansions are expected to remain and are NOT checked here.)
if grep -nE '@@[A-Z_]+@@' "${tmp}"; then
  die "unstamped @@PLACEHOLDER@@ remains in output (see lines above) — missing input?"
fi

mv "${tmp}" "${OUT}"
trap - EXIT INT TERM
echo "stamp-config: wrote ${OUT} (public_url=${PUBLIC_URL}, region=${AWS_REGION})"

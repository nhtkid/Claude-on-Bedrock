#!/usr/bin/env bash
# Produce a non-secret, best-effort inventory for successful and failed runs.

set -uo pipefail

export AWS_PAGER=""

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
STATE_FILE="${STATE_FILE:-${ROOT_DIR}/.deployment-state.json}"
SUMMARY_FILE="${SUMMARY_FILE:-${ROOT_DIR}/deployment-summary.json}"
REQUESTED_STATUS="${1:-unknown}"

if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi
STATE_JSON='{}'
[[ -f "${STATE_FILE}" ]] && STATE_JSON="$(cat "${STATE_FILE}")"

AWS_REGION="${AWS_REGION:-$(printf '%s' "${STATE_JSON}" | jq -r '.aws.region // "ap-southeast-2"')}"
AWS_PROFILE="${AWS_PROFILE:-$(printf '%s' "${STATE_JSON}" | jq -r '.aws.profile // empty')}"
STACK_NAME="$(printf '%s' "${STATE_JSON}" | jq -r '.cloudformation.stack_name // "ClaudeGatewayStack"')"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE}" ]] && export AWS_PROFILE

CALLER_JSON='{}'
STACK_JSON='{}'
RESOURCE_JSON='[]'
if command -v aws >/dev/null 2>&1 && CALLER_RAW="$(aws sts get-caller-identity --output json 2>/dev/null)"; then
  CALLER_JSON="${CALLER_RAW}"
  if STACK_RAW="$(aws cloudformation describe-stacks --stack-name "${STACK_NAME}" --output json 2>/dev/null)"; then
    STACK_JSON="$(printf '%s' "${STACK_RAW}" | jq '.Stacks[0]')"
    RESOURCE_RAW="$(aws cloudformation list-stack-resources --stack-name "${STACK_NAME}" --output json 2>/dev/null || printf '{"StackResourceSummaries":[]}')"
    RESOURCE_JSON="$(printf '%s' "${RESOURCE_RAW}" | jq '[.StackResourceSummaries[] | {logical_id:.LogicalResourceId,type:.ResourceType,physical_id:.PhysicalResourceId,status:.ResourceStatus,status_reason:(.ResourceStatusReason // null)}]')"
  fi
fi

GENERATED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
SUMMARY_JSON="$(jq -n \
  --arg generated_at "${GENERATED_AT}" --arg requested_status "${REQUESTED_STATUS}" \
  --arg stack_name "${STACK_NAME}" --arg region "${AWS_REGION}" \
  --arg gateway_hostname "${GATEWAY_HOSTNAME:-}" --arg admin_hostname "${ADMIN_HOSTNAME:-}" \
  --arg vpc_id "${VPC_ID:-}" --arg zone_id "${HOSTED_ZONE_ID:-}" \
  --arg zone_name "${HOSTED_ZONE_NAME:-}" --arg certificate_arn "${CERT_ARN:-}" \
  --arg tenant_id "${ENTRA_TENANT_ID:-}" --arg client_id "${OIDC_CLIENT_ID:-}" \
  --arg cleanup './destroy.sh --all-created' \
  --argjson state "${STATE_JSON}" --argjson caller "${CALLER_JSON}" \
  --argjson stack "${STACK_JSON}" --argjson resources "${RESOURCE_JSON}" \
  '{schema_version:1,generated_at:$generated_at,deployment_status:$requested_status,last_run:($state.last_run // {}),
    aws:{account_id:($caller.Account // $state.aws.account_id // null),operator_arn:($caller.Arn // $state.aws.caller_arn // null),region:$region},
    cloudformation:{stack_name:$stack_name,status:($stack.StackStatus // "NOT_FOUND"),outputs:([($stack.Outputs // [])[] | {key:.OutputKey,value:.OutputValue}]),resources:$resources},
    entra:{tenant_id:(if $tenant_id=="" then ($state.entra.tenant_id // null) else $tenant_id end),client_id:(if $client_id=="" then ($state.entra.client_id // null) else $client_id end),object_id:($state.entra.object_id // null),service_principal_id:($state.entra.service_principal_id // null),managed_by_deployer:($state.entra.managed_by_deployer // false)},
    endpoints:{gateway:(if $gateway_hostname=="" then null else "https://"+$gateway_hostname end),admin:(if $admin_hostname=="" then null else "https://"+$admin_hostname end),oidc_redirect:(if $gateway_hostname=="" then null else "https://"+$gateway_hostname+"/oauth/callback" end)},
    imported_prerequisites:{vpc_id:(if $vpc_id=="" then ($state.prerequisites.vpc_id // null) else $vpc_id end),private_hosted_zone_id:(if $zone_id=="" then ($state.prerequisites.private_hosted_zone_id // null) else $zone_id end),private_hosted_zone_name:(if $zone_name=="" then null else $zone_name end),certificate_arn:(if $certificate_arn=="" then ($state.prerequisites.certificate_arn // null) else $certificate_arn end)},
    cdk_bootstrap:($state.cdk_bootstrap // {created_by_deployer:false}),
    artifacts:($state.artifacts // {}),cleanup:{command:$cleanup,preview_command:"./destroy.sh --all-created --dry-run",scope:"Deletes deployer-owned CloudFormation, Entra and generated local resources; imported network/DNS/certificate prerequisites remain. CDKToolkit remains unless separately requested and journaled as deployer-created."}}')"

temporary="$(mktemp "${SUMMARY_FILE}.XXXXXX")"
printf '%s\n' "${SUMMARY_JSON}" > "${temporary}"
chmod 600 "${temporary}"
mv "${temporary}" "${SUMMARY_FILE}"

printf '\nResource summary (%s)\n' "${REQUESTED_STATUS}"
printf '  File:             %s\n' "${SUMMARY_FILE}"
printf '  AWS account:      %s (%s)\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.aws.account_id // "not authenticated"')" "${AWS_REGION}"
printf '  Stack:            %s [%s]\n' "${STACK_NAME}" "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.status')"
printf '  Entra app:        %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.entra.client_id // "not created"')"
printf '  Gateway:          %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.endpoints.gateway // "not created"')"
printf '  Admin console:    %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.endpoints.admin // "not created"')"
printf '  Stack resources:  %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.resources | length')"
printf '  Imported VPC:     %s (retained)\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.imported_prerequisites.vpc_id // "not recorded"')"
printf '  Undo command:     ./destroy.sh --all-created\n'

if [[ "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.resources | length')" -gt 0 ]]; then
  printf '\nCreated/managed CloudFormation resources\n'
  printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.resources[] | "  - \(.type): \(.physical_id // .logical_id) [\(.status)]"'
fi

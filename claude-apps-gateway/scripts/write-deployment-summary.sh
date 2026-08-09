#!/usr/bin/env bash
# Produce a non-secret inventory after success or failure, including every
# resource's explicit ownership origin and cleanup action.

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
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE}" ]] && export AWS_PROFILE

CALLER_JSON='{}'
CLOUDFORMATION_JSON='[]'
if command -v aws >/dev/null 2>&1 && CALLER_RAW="$(aws sts get-caller-identity --output json 2>/dev/null)"; then
  CALLER_JSON="${CALLER_RAW}"
fi
STACK_NAMES="$(printf '%s' "${STATE_JSON}" | jq -r '
  if ((.cloudformation.stacks // []) | length) > 0
  then .cloudformation.stacks[].name
  else (.cloudformation.stack_name // "ClaudeGatewayStack") end' | awk 'NF && !seen[$0]++')"
while IFS= read -r stack_name; do
  [[ -n "${stack_name}" ]] || continue
  STACK_JSON='{}'; RESOURCE_JSON='[]'
  if command -v aws >/dev/null 2>&1 \
      && STACK_RAW="$(aws cloudformation describe-stacks --stack-name "${stack_name}" --output json 2>/dev/null)"; then
    STACK_JSON="$(printf '%s' "${STACK_RAW}" | jq '.Stacks[0]')"
    RESOURCE_RAW="$(aws cloudformation list-stack-resources --stack-name "${stack_name}" --output json 2>/dev/null \
      || printf '{"StackResourceSummaries":[]}')"
    RESOURCE_JSON="$(printf '%s' "${RESOURCE_RAW}" | jq '[.StackResourceSummaries[] | {
      logical_id:.LogicalResourceId,type:.ResourceType,physical_id:.PhysicalResourceId,
      status:.ResourceStatus,status_reason:(.ResourceStatusReason // null)}]')"
  fi
  CLOUDFORMATION_JSON="$(jq -n --argjson current "${CLOUDFORMATION_JSON}" --arg name "${stack_name}" \
    --argjson stack "${STACK_JSON}" --argjson resources "${RESOURCE_JSON}" \
    '$current + [{name:$name,status:($stack.StackStatus // "NOT_FOUND"),
      outputs:[($stack.Outputs // [])[] | {key:.OutputKey,value:.OutputValue}],resources:$resources}]')"
done <<< "${STACK_NAMES}"

GENERATED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
SUMMARY_JSON="$(jq -n \
  --arg generated_at "${GENERATED_AT}" --arg requested_status "${REQUESTED_STATUS}" \
  --arg region "${AWS_REGION}" --arg gateway_hostname "${GATEWAY_HOSTNAME:-}" \
  --arg admin_hostname "${ADMIN_HOSTNAME:-}" --arg tenant_id "${ENTRA_TENANT_ID:-}" \
  --arg client_id "${OIDC_CLIENT_ID:-}" --arg cleanup './destroy.sh --all-created' \
  --argjson state "${STATE_JSON}" --argjson caller "${CALLER_JSON}" \
  --argjson stacks "${CLOUDFORMATION_JSON}" '
  {schema_version:2,generated_at:$generated_at,deployment_status:$requested_status,
    deployment_id:($state.deployment.id // null),last_run:($state.last_run // {}),
    mode:($state.configuration.mode // null),
    aws:{account_id:($caller.Account // $state.aws.account_id // null),
      operator_arn:($caller.Arn // $state.aws.caller_arn // null),region:$region},
    cloudformation:{stacks:$stacks,
      resource_count:([$stacks[].resources[]] | length)},
    ownership:{resources:($state.resources // []),
      created_by_deployment:([($state.resources // [])[] | select(.origin=="created_by_deployment")]),
      imported_reused:([($state.resources // [])[] | select(.origin=="imported_reused")]),
      created_outside_gateway_stack:([($state.resources // [])[] | select(.origin=="created_outside_gateway_stack")])},
    entra:{tenant_id:(if $tenant_id=="" then ($state.entra.tenant_id // null) else $tenant_id end),
      client_id:(if $client_id=="" then ($state.entra.client_id // null) else $client_id end),
      object_id:($state.entra.object_id // null),service_principal_id:($state.entra.service_principal_id // null),
      managed_by_deployer:($state.entra.managed_by_deployer // false)},
    endpoints:{gateway:(if $gateway_hostname=="" then null else "https://"+$gateway_hostname end),
      admin:(if $admin_hostname=="" then null else "https://"+$admin_hostname end),
      oidc_redirect:(if $gateway_hostname=="" then null else "https://"+$gateway_hostname+"/oauth/callback" end)},
    cdk_bootstrap:($state.cdk_bootstrap // {created_by_deployer:false}),artifacts:($state.artifacts // {}),
    cleanup:{command:$cleanup,preview_command:"./destroy.sh --all-created --dry-run",
      scope:"Deletes only resources whose journal origin proves deployer ownership; imported corporate resources remain."}}
  ')"

temporary="$(mktemp "${SUMMARY_FILE}.XXXXXX")"
printf '%s\n' "${SUMMARY_JSON}" > "${temporary}"
chmod 600 "${temporary}"
mv "${temporary}" "${SUMMARY_FILE}"

printf '\nResource summary (%s)\n' "${REQUESTED_STATUS}"
printf '  File:              %s\n' "${SUMMARY_FILE}"
printf '  AWS account:       %s (%s)\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.aws.account_id // "not authenticated"')" "${AWS_REGION}"
printf '  Stacks:            %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.stacks | length')"
printf '  Stack resources:   %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.cloudformation.resource_count')"
printf '  Created:           %s stack-owned + %s external\n' \
  "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.ownership.created_by_deployment | length')" \
  "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.ownership.created_outside_gateway_stack | length')"
printf '  Imported/retained: %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.ownership.imported_reused | length')"
printf '  Gateway:           %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.endpoints.gateway // "not created"')"
printf '  Admin console:     %s\n' "$(printf '%s' "${SUMMARY_JSON}" | jq -r '.endpoints.admin // "not created"')"
printf '  Exact cleanup:     ./destroy.sh --all-created\n'

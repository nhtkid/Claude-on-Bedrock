#!/usr/bin/env bash
# Delete only resources whose journal origin proves deployment ownership.

set -euo pipefail
export AWS_PAGER=""

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
STATE_FILE="${STATE_FILE:-${ROOT_DIR}/.deployment-state.json}"
SUMMARY_FILE="${SUMMARY_FILE:-${ROOT_DIR}/deployment-summary.json}"
ALL_CREATED=false
PURGE_LOCAL=false
INCLUDE_CDK_BOOTSTRAP=false
DRY_RUN=false

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: ./destroy.sh [options]

  --all-created           Delete every journaled deployer-owned runtime, access,
                          network and external resource. Imported resources stay.
  --purge-local           Remove generated local artifacts; archive state/config.
  --include-cdk-bootstrap Delete CDKToolkit only when the journal proves ownership.
  --dry-run               Print the ownership-resolved plan; change nothing.
  -h, --help              Show this help.

With no options, only the deployer-owned ClaudeGatewayStack runtime is deleted.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all-created) ALL_CREATED=true; PURGE_LOCAL=true ;;
    --purge-local) PURGE_LOCAL=true ;;
    --include-cdk-bootstrap) INCLUDE_CDK_BOOTSTRAP=true ;;
    --dry-run) DRY_RUN=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown option: $1" ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || die 'jq is required for ownership-safe cleanup.'
[[ -f "${STATE_FILE}" || -f "${CONFIG_FILE}" ]] \
  || die 'No configuration or deployment journal exists; ownership cannot be proven.'
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/deployment-state.sh"
if [[ -f "${STATE_FILE}" ]]; then deployment_state_merge "${STATE_FILE}" '{}'; fi
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi
STATE_JSON='{}'
[[ -f "${STATE_FILE}" ]] && STATE_JSON="$(cat "${STATE_FILE}")"
state_value() { printf '%s' "${STATE_JSON}" | jq -r "$1 // empty"; }

AWS_REGION="${AWS_REGION:-$(state_value '.aws.region')}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
AWS_PROFILE="${AWS_PROFILE:-$(state_value '.aws.profile')}"
EXPECTED_ACCOUNT_ID="$(state_value '.aws.account_id')"
DEPLOYMENT_ID="${DEPLOYMENT_ID:-$(state_value '.deployment.id')}"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE}" ]] && export AWS_PROFILE

command -v aws >/dev/null 2>&1 || die 'AWS CLI is required for cleanup.'
if ! aws sts get-caller-identity >/dev/null 2>&1; then
  if [[ -n "${AWS_PROFILE}" && -n "$(aws configure get login_session --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]]; then
    [[ "${NON_INTERACTIVE:-false}" != 'true' ]] \
      || die "Session expired. Run aws login --remote --profile '${AWS_PROFILE}' --region '${AWS_REGION}'."
    aws logout --profile "${AWS_PROFILE}" >/dev/null 2>&1 || true
    aws login --remote --profile "${AWS_PROFILE}" --region "${AWS_REGION}"
  elif [[ -n "${AWS_PROFILE}" ]]; then
    aws sso login --profile "${AWS_PROFILE}"
  fi
fi
aws sts get-caller-identity >/dev/null 2>&1 || die 'AWS authentication is required for cleanup.'
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
[[ -z "${EXPECTED_ACCOUNT_ID}" || "${ACCOUNT_ID}" == "${EXPECTED_ACCOUNT_ID}" ]] \
  || die "Current AWS account ${ACCOUNT_ID} does not match journal account ${EXPECTED_ACCOUNT_ID}."
[[ "${CALLER_ARN}" != *:root ]] \
  || warn 'Cleanup is authenticated as AWS root. Continuing only within the journaled deployment scope.'

owned_stack_names() {
  if [[ "${ALL_CREATED}" == 'true' ]]; then
    printf '%s' "${STATE_JSON}" | jq -r '
      ["ClaudeGatewayStack","ClaudeGatewayAccessStack","ClaudeGatewayNetworkStack"][] as $wanted
      | select(any(. as $root | ($root.cloudformation.stacks // [] )[]?;
          .name == $wanted and .origin == "created_by_deployment")) | $wanted'
  else
    printf '%s' "${STATE_JSON}" | jq -r '
      (.cloudformation.stacks // [])[]
      | select(.name == "ClaudeGatewayStack" and .origin == "created_by_deployment") | .name'
  fi
}

STACKS_TO_DELETE="$(owned_stack_names)"
CREATED_COUNT="$(printf '%s' "${STATE_JSON}" | jq '[.resources[]? | select(.origin=="created_by_deployment")] | length')"
EXTERNAL_COUNT="$(printf '%s' "${STATE_JSON}" | jq '[.resources[]? | select(.origin=="created_outside_gateway_stack")] | length')"
IMPORTED_COUNT="$(printf '%s' "${STATE_JSON}" | jq '[.resources[]? | select(.origin=="imported_reused")] | length')"

printf '\nCleanup plan resolved from schema-v%s ownership journal\n' "$(state_value '.schema_version')"
printf '  AWS caller:        %s\n' "${CALLER_ARN}"
printf '  AWS account:       %s (%s)\n' "${ACCOUNT_ID}" "${AWS_REGION}"
printf '  Deployment ID:     %s\n' "${DEPLOYMENT_ID:-legacy}"
printf '  Stack resources:   %s deployer-owned\n' "${CREATED_COUNT}"
printf '  External resources:%s deployer-owned\n' "${EXTERNAL_COUNT}"
printf '  Imported resources:%s retained\n' "${IMPORTED_COUNT}"
printf '  Stack order:       %s\n' "$(printf '%s' "${STACKS_TO_DELETE}" | tr '\n' ' ')"
printf '  Imported assets:   always retained; no ownership is inferred from .env IDs\n'
printf '  Local state:       %s\n' "$([[ "${PURGE_LOCAL}" == true ]] && printf 'archive config/state/summary; destroy private keys' || printf retain)"
printf '  CDK bootstrap:     %s\n\n' "$([[ "${INCLUDE_CDK_BOOTSTRAP}" == true ]] && printf 'delete only if journaled as owned' || printf retain)"

if [[ "${DRY_RUN}" == 'true' ]]; then
  info 'Dry run complete; nothing was changed.'
  exit 0
fi
if [[ "${NON_INTERACTIVE:-false}" != 'true' ]]; then
  read -r -p "Type ${DEPLOYMENT_ID:-ClaudeGatewayStack} to confirm: " confirmation
  [[ "${confirmation}" == "${DEPLOYMENT_ID:-ClaudeGatewayStack}" ]] || die 'Cleanup cancelled.'
fi

stack_status() {
  aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true
}

delete_stack() {
  local stack_name="$1" status db_id deletion_protection
  status="$(stack_status "${stack_name}")"
  [[ -n "${status}" ]] || { info "${stack_name} is already absent."; return; }
  if [[ "${status}" == *_IN_PROGRESS ]]; then
    info "Waiting for ${stack_name} (${status}) before deletion."
    for _attempt in $(seq 1 90); do
      sleep 10
      status="$(stack_status "${stack_name}")"
      [[ -z "${status}" || "${status}" != *_IN_PROGRESS ]] && break
    done
    [[ "${status}" != *_IN_PROGRESS ]] || die "${stack_name} remained ${status} for 15 minutes."
  fi
  db_id="$(aws cloudformation list-stack-resources --stack-name "${stack_name}" \
    --query "StackResourceSummaries[?ResourceType=='AWS::RDS::DBInstance'].PhysicalResourceId | [0]" \
    --output text 2>/dev/null || true)"
  if [[ -n "${db_id}" && "${db_id}" != 'None' ]]; then
    deletion_protection="$(aws rds describe-db-instances --db-instance-identifier "${db_id}" \
      --query 'DBInstances[0].DeletionProtection' --output text 2>/dev/null || true)"
    [[ "${deletion_protection}" != 'True' && "${deletion_protection}" != 'true' ]] \
      || die "RDS deletion protection is enabled on ${db_id}; follow docs/teardown.md."
  fi
  info "Deleting deployer-owned stack ${stack_name}."
  aws cloudformation delete-stack --stack-name "${stack_name}"
  if ! aws cloudformation wait stack-delete-complete --stack-name "${stack_name}"; then
    # shellcheck disable=SC2016 # AWS JMESPath backticks are literals.
    aws cloudformation describe-stack-events --stack-name "${stack_name}" \
      --query 'StackEvents[?ResourceStatus==`DELETE_FAILED`].[LogicalResourceId,ResourceStatusReason]' \
      --output table >&2 || true
    deployment_state_record_cleanup "${STATE_FILE}" failed "Stack deletion failed: ${stack_name}" || true
    die "CloudFormation failed to delete ${stack_name}; fix the listed dependency and rerun."
  fi
}

# Runtime then private access. The network is intentionally held until external
# hosted-zone associations have been removed below.
for stack_name in ClaudeGatewayStack ClaudeGatewayAccessStack; do
  printf '%s\n' "${STACKS_TO_DELETE}" | grep -Fxq "${stack_name}" && delete_stack "${stack_name}"
done

if [[ "${ALL_CREATED}" == 'true' ]]; then
  while IFS=$'\t' read -r resource_type physical_id cleanup_action; do
    [[ -n "${physical_id}" ]] || continue
    case "${cleanup_action}" in
      route53_disassociate_vpc)
        zone_id="${physical_id%%:*}"; vpc_id="${physical_id#*:}"
        aws route53 disassociate-vpc-from-hosted-zone --hosted-zone-id "${zone_id}" \
          --vpc "VPCRegion=${AWS_REGION},VPCId=${vpc_id}" >/dev/null 2>&1 || true
        deployment_state_mark_resource "${STATE_FILE}" "${resource_type}" "${physical_id}" deleted || true
        ;;
    esac
  done < <(printf '%s' "${STATE_JSON}" | jq -r '.resources[]? | select(.origin=="created_outside_gateway_stack") | [.resource_type,.physical_id,.cleanup_action] | @tsv')
  printf '%s\n' "${STACKS_TO_DELETE}" | grep -Fxq ClaudeGatewayNetworkStack \
    && delete_stack ClaudeGatewayNetworkStack

  while IFS=$'\t' read -r resource_type physical_id cleanup_action; do
    [[ -n "${physical_id}" ]] || continue
    case "${cleanup_action}" in
      acm_delete_certificate)
        aws acm delete-certificate --certificate-arn "${physical_id}" >/dev/null 2>&1 || true ;;
      secretsmanager_delete_secret)
        aws secretsmanager delete-secret --secret-id "${physical_id}" --force-delete-without-recovery >/dev/null 2>&1 || true ;;
      entra_delete_application|route53_disassociate_vpc|retain|retain_unless_explicit) continue ;;
      *) warn "Unknown cleanup action '${cleanup_action}' for ${physical_id}; retained for safety."; continue ;;
    esac
    deployment_state_mark_resource "${STATE_FILE}" "${resource_type}" "${physical_id}" deleted || true
  done < <(printf '%s' "${STATE_JSON}" | jq -r '.resources[]? | select(.origin=="created_outside_gateway_stack") | [.resource_type,.physical_id,.cleanup_action] | @tsv')
fi

ENTRA_MANAGED="$(state_value '.entra.managed_by_deployer')"
ENTRA_CLIENT_ID="$(state_value '.entra.client_id')"
ENTRA_TENANT_ID="${ENTRA_TENANT_ID:-$(state_value '.entra.tenant_id')}"
ENTRA_ASSIGNMENT_COUNT="$(printf '%s' "${STATE_JSON}" | jq \
  '[.resources[]? | select(.origin=="created_outside_gateway_stack" and .resource_type=="Microsoft.Graph/appRoleAssignment")] | length')"
if [[ "${ALL_CREATED}" == 'true' && ( "${ENTRA_MANAGED}" == 'true' || "${ENTRA_ASSIGNMENT_COUNT}" -gt 0 ) ]]; then
  command -v az >/dev/null 2>&1 || die 'Azure CLI is required to remove deployer-owned Entra resources.'
  AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
  if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
    az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
  fi
  while IFS=$'\t' read -r assignment_id cleanup_action; do
    [[ "${cleanup_action}" == entra_delete_app_role_assignment:* ]] || continue
    service_principal_id="${cleanup_action#*:}"
    az rest --method DELETE \
      --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${service_principal_id}/appRoleAssignedTo/${assignment_id}" \
      >/dev/null 2>&1 || true
    deployment_state_mark_resource "${STATE_FILE}" Microsoft.Graph/appRoleAssignment \
      "${assignment_id}" deleted || true
  done < <(printf '%s' "${STATE_JSON}" | jq -r \
    '.resources[]? | select(.origin=="created_outside_gateway_stack" and .resource_type=="Microsoft.Graph/appRoleAssignment") | [.physical_id,.cleanup_action] | @tsv')
fi
if [[ "${ALL_CREATED}" == 'true' && "${ENTRA_MANAGED}" == 'true' && -n "${ENTRA_CLIENT_ID}" ]]; then
  if az ad app show --id "${ENTRA_CLIENT_ID}" >/dev/null 2>&1; then
    az ad app delete --id "${ENTRA_CLIENT_ID}"
  fi
  deployment_state_mark_resource "${STATE_FILE}" Microsoft.Graph/application "${ENTRA_CLIENT_ID}" deleted || true
elif [[ "${ALL_CREATED}" == 'true' && -n "${ENTRA_CLIENT_ID}" ]]; then
  info "Retained imported Entra application ${ENTRA_CLIENT_ID}."
fi

if [[ "${INCLUDE_CDK_BOOTSTRAP}" == 'true' ]]; then
  [[ "$(state_value '.cdk_bootstrap.created_by_deployer')" == 'true' ]] \
    || die 'The journal does not prove ownership of CDKToolkit; refusing deletion.'
  if aws cloudformation describe-stacks --stack-name CDKToolkit >/dev/null 2>&1; then
    aws cloudformation delete-stack --stack-name CDKToolkit
    aws cloudformation wait stack-delete-complete --stack-name CDKToolkit \
      || die 'CDKToolkit deletion failed; it may still contain shared assets.'
  fi
fi

deployment_state_record_cleanup "${STATE_FILE}" succeeded 'Only journaled deployer-owned resources were removed' || true

if [[ "${ALL_CREATED}" == 'true' && -n "${DEPLOYMENT_ID}" ]]; then
  for _attempt in 1 2 3 4 5 6; do
    if ! REMAINING_TAGGED_ARNS="$(aws resourcegroupstaggingapi get-resources \
      --tag-filters "Key=ClaudeGatewayDeploymentId,Values=${DEPLOYMENT_ID}" \
      --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null)"; then
      die 'Tagged-resource reconciliation could not run; state was retained for a safe retry.'
    fi
    [[ -z "${REMAINING_TAGGED_ARNS}" || "${REMAINING_TAGGED_ARNS}" == None ]] && break
    sleep 5
  done
  if [[ -n "${REMAINING_TAGGED_ARNS:-}" && "${REMAINING_TAGGED_ARNS}" != None ]]; then
    deployment_state_record_cleanup "${STATE_FILE}" failed \
      "Tagged-resource reconciliation found survivors: ${REMAINING_TAGGED_ARNS}" || true
    die "Tagged-resource reconciliation found deployer-owned survivors: ${REMAINING_TAGGED_ARNS}"
  fi
  while IFS= read -r reconciled_arn; do
    deployment_state_mark_resource "${STATE_FILE}" AWS::TaggedResource "${reconciled_arn}" deleted || true
  done < <(printf '%s' "${STATE_JSON}" | jq -r \
    '.resources[]? | select(.resource_type=="AWS::TaggedResource" and .origin=="created_by_deployment") | .physical_id')
fi

if [[ "${PURGE_LOCAL}" == 'true' ]]; then
  ARCHIVE_DIR="${ROOT_DIR}/.cleanup-archive/$(date -u '+%Y%m%dT%H%M%SZ')"
  mkdir -p "${ARCHIVE_DIR}"
  for generated_file in "${ROOT_DIR}/cdk/gateway.yaml" "${ROOT_DIR}/cdk/claude"; do
    [[ -f "${generated_file}" ]] && mv "${generated_file}" "${ARCHIVE_DIR}/"
  done
  [[ -f "${SUMMARY_FILE}" ]] && mv "${SUMMARY_FILE}" "${ARCHIVE_DIR}/"
  [[ -f "${CONFIG_FILE}" ]] && mv "${CONFIG_FILE}" "${ARCHIVE_DIR}/"
  [[ -f "${STATE_FILE}" ]] && mv "${STATE_FILE}" "${ARCHIVE_DIR}/"
  VPN_DIR="${ROOT_DIR}/.vpn/${DEPLOYMENT_ID}"
  if [[ -n "${DEPLOYMENT_ID}" && -d "${VPN_DIR}" && "${VPN_DIR}" == "${ROOT_DIR}/.vpn/"* ]]; then
    rm -rf "${VPN_DIR}"
  fi
  info "Archived recoverable state in ${ARCHIVE_DIR}; sensitive local VPN/private TLS keys were destroyed, not archived."
fi

printf '\nCleanup complete. Imported corporate infrastructure was retained.\n'

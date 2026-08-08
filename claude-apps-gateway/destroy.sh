#!/usr/bin/env bash
# Reconcile and remove deployer-owned resources after complete or partial runs.
# Imported VPC, VPN, subnets, route tables, hosted zone and certificate remain.

set -euo pipefail

export AWS_PAGER=""

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
STATE_FILE="${STATE_FILE:-${ROOT_DIR}/.deployment-state.json}"
SUMMARY_FILE="${SUMMARY_FILE:-${ROOT_DIR}/deployment-summary.json}"
LIFECYCLE_LIB="${ROOT_DIR}/scripts/deployment-state.sh"
STACK_NAME="ClaudeGatewayStack"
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

  --all-created           Delete the gateway stack, its dedicated Entra app,
                          and generated local artifacts. Works after partial runs.
  --purge-local           Also remove generated local build artifacts (implied by
                          --all-created); configuration and journals are archived.
  --include-cdk-bootstrap Delete CDKToolkit only if the journal proves this deployer
                          created it. This is opt-in because CDK bootstrap is shared.
  --dry-run               Show the resolved cleanup scope without deleting anything.
  -h, --help              Show this help.

With no options, only ClaudeGatewayStack is deleted. Imported VPN/network, DNS zone,
certificate and workstation tools are always retained.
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

command -v jq >/dev/null 2>&1 || die "jq is required to read the deployment journal."
[[ -f "${LIFECYCLE_LIB}" ]] || die "Missing lifecycle helper: ${LIFECYCLE_LIB}"
# shellcheck disable=SC1090
source "${LIFECYCLE_LIB}"

if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi
STATE_JSON='{}'
if [[ -f "${STATE_FILE}" ]] && jq -e . "${STATE_FILE}" >/dev/null 2>&1; then
  STATE_JSON="$(cat "${STATE_FILE}")"
fi
[[ -f "${CONFIG_FILE}" || -f "${STATE_FILE}" ]] \
  || die "No .env or deployment journal exists. There is no safely attributable deployment to clean up."

state_value() { printf '%s' "${STATE_JSON}" | jq -r "$1 // empty"; }
AWS_REGION="${AWS_REGION:-$(state_value '.aws.region')}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
AWS_PROFILE="${AWS_PROFILE:-$(state_value '.aws.profile')}"
STACK_NAME="$(state_value '.cloudformation.stack_name')"
STACK_NAME="${STACK_NAME:-ClaudeGatewayStack}"
EXPECTED_ACCOUNT_ID="$(state_value '.aws.account_id')"
ENTRA_TENANT_ID="${ENTRA_TENANT_ID:-$(state_value '.entra.tenant_id')}"
OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-$(state_value '.entra.client_id')}"
ENTRA_APP_MANAGED="${ENTRA_APP_MANAGED:-$(state_value '.entra.managed_by_deployer')}"
ENTRA_APP_MANAGED="${ENTRA_APP_MANAGED:-false}"
BOOTSTRAP_MANAGED="$(state_value '.cdk_bootstrap.created_by_deployer')"
BOOTSTRAP_MANAGED="${BOOTSTRAP_MANAGED:-false}"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE}" ]] && export AWS_PROFILE

command -v aws >/dev/null 2>&1 || die "AWS CLI is required for cleanup."
if ! aws sts get-caller-identity >/dev/null 2>&1; then
  if [[ -n "${AWS_PROFILE}" ]]; then
    if [[ -n "$(aws configure get login_session --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]]; then
      [[ "${NON_INTERACTIVE:-false}" != "true" ]] \
        || die "AWS console-login session is expired. Run: aws login --remote --profile '${AWS_PROFILE}' --region '${AWS_REGION}'"
      info "AWS console-login session is expired; starting cross-device sign-in for profile ${AWS_PROFILE}."
      aws logout --profile "${AWS_PROFILE}" >/dev/null 2>&1 || true
      aws login --remote --profile "${AWS_PROFILE}" --region "${AWS_REGION}" || die "AWS sign-in failed."
    else
      info "AWS session is missing or expired; starting IAM Identity Center sign-in for profile ${AWS_PROFILE}."
      aws sso login --profile "${AWS_PROFILE}" || die "AWS sign-in failed."
    fi
  fi
fi
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS authentication is required for cleanup."
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
if [[ "${CALLER_ARN}" == *:root ]]; then
  warn "Cleanup is authenticated as the AWS account root user. Continuing for this test environment; a named administrative role/profile is strongly recommended."
fi
[[ -z "${EXPECTED_ACCOUNT_ID}" || "${ACCOUNT_ID}" == "${EXPECTED_ACCOUNT_ID}" ]] \
  || die "Current AWS account ${ACCOUNT_ID} does not match journal account ${EXPECTED_ACCOUNT_ID}."

STACK_EXISTS=false
STACK_STATUS="NOT_FOUND"
if aws cloudformation describe-stacks --stack-name "${STACK_NAME}" >/dev/null 2>&1; then
  STACK_EXISTS=true
  STACK_STATUS="$(aws cloudformation describe-stacks --stack-name "${STACK_NAME}" --query 'Stacks[0].StackStatus' --output text)"
fi

DELETE_ENTRA=false
if [[ "${ALL_CREATED}" == "true" && "${ENTRA_APP_MANAGED}" == "true" && -n "${OIDC_CLIENT_ID}" ]]; then
  DELETE_ENTRA=true
fi

printf '\nCleanup plan\n'
printf '  AWS caller:       %s\n' "${CALLER_ARN}"
printf '  AWS account:      %s (%s)\n' "${ACCOUNT_ID}" "${AWS_REGION}"
printf '  Gateway stack:    %s [%s]\n' "${STACK_NAME}" "${STACK_STATUS}"
printf '  Dedicated Entra:  %s\n' "$([[ "${DELETE_ENTRA}" == "true" ]] && printf 'delete %s' "${OIDC_CLIENT_ID}" || printf 'retain/not recorded')"
printf '  Local artifacts:  %s\n' "$([[ "${PURGE_LOCAL}" == "true" ]] && printf 'remove; archive journal/config' || printf 'retain')"
printf '  CDK bootstrap:    %s\n' "$([[ "${INCLUDE_CDK_BOOTSTRAP}" == "true" ]] && printf 'delete if deployer-owned' || printf 'retain (shared prerequisite)')"
printf '  Imported assets:  retain VPC, VPN, subnets, routes, hosted zone and certificate\n\n'

if [[ "${DRY_RUN}" == "true" ]]; then
  info "Dry run complete; nothing was changed."
  exit 0
fi
if [[ "${NON_INTERACTIVE:-false}" != "true" ]]; then
  read -r -p "Type ${STACK_NAME} to confirm this cleanup plan: " confirmation
  [[ "${confirmation}" == "${STACK_NAME}" ]] || die "Cleanup cancelled."
fi

if [[ "${STACK_EXISTS}" == "true" ]]; then
  if [[ "${STACK_STATUS}" == *_IN_PROGRESS ]]; then
    info "${STACK_NAME} is currently ${STACK_STATUS}; waiting for CloudFormation to reach a deletable state."
    for attempt in $(seq 1 90); do
      if ! aws cloudformation describe-stacks --stack-name "${STACK_NAME}" >/dev/null 2>&1; then
        STACK_EXISTS=false
        break
      fi
      STACK_STATUS="$(aws cloudformation describe-stacks --stack-name "${STACK_NAME}" --query 'Stacks[0].StackStatus' --output text)"
      [[ "${STACK_STATUS}" != *_IN_PROGRESS ]] && break
      sleep 10
    done
    [[ "${STACK_STATUS}" != *_IN_PROGRESS ]] \
      || die "CloudFormation remained ${STACK_STATUS} for 15 minutes. Inspect its events, then rerun cleanup."
  fi
fi

if [[ "${STACK_EXISTS}" == "true" ]]; then
  DB_INSTANCE_ID="$(aws cloudformation list-stack-resources --stack-name "${STACK_NAME}" \
    --query "StackResourceSummaries[?ResourceType=='AWS::RDS::DBInstance'].PhysicalResourceId | [0]" \
    --output text 2>/dev/null || true)"
  if [[ -n "${DB_INSTANCE_ID}" && "${DB_INSTANCE_ID}" != "None" ]]; then
    DB_DELETION_PROTECTION="$(aws rds describe-db-instances --db-instance-identifier "${DB_INSTANCE_ID}" \
      --query 'DBInstances[0].DeletionProtection' --output text 2>/dev/null || true)"
    if [[ "${DB_DELETION_PROTECTION}" == "True" || "${DB_DELETION_PROTECTION}" == "true" ]]; then
      die "RDS deletion protection is enabled on ${DB_INSTANCE_ID}. Follow docs/teardown.md before retrying."
    fi
  fi
  info "Deleting ${STACK_NAME}. CloudFormation also handles incomplete/rolled-back deployments."
  aws cloudformation delete-stack --stack-name "${STACK_NAME}"
  if ! aws cloudformation wait stack-delete-complete --stack-name "${STACK_NAME}"; then
    aws cloudformation describe-stack-events --stack-name "${STACK_NAME}" \
      --query 'StackEvents[?ResourceStatus==`DELETE_FAILED`].[LogicalResourceId,ResourceStatusReason]' \
      --output table >&2 || true
    deployment_state_record_cleanup "${STATE_FILE}" failed "CloudFormation deletion failed" || true
    die "CloudFormation cleanup failed; inspect the failed resources shown above, then rerun this command."
  fi
else
  info "Gateway stack is absent; continuing with any journaled Entra/local cleanup."
fi

if [[ "${DELETE_ENTRA}" == "true" ]]; then
  command -v az >/dev/null 2>&1 || die "Azure CLI is required to delete the journaled Entra app."
  [[ -n "${ENTRA_TENANT_ID}" ]] || die "The Entra tenant ID is missing from both .env and the journal."
  AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
  if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
    info "Starting Microsoft Entra device-code login for tenant ${ENTRA_TENANT_ID}."
    az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
  fi
  if az ad app show --id "${OIDC_CLIENT_ID}" >/dev/null 2>&1; then
    az ad app delete --id "${OIDC_CLIENT_ID}"
    info "Deleted deployer-managed Entra application ${OIDC_CLIENT_ID}."
  else
    info "Journaled Entra application ${OIDC_CLIENT_ID} is already absent."
  fi
elif [[ "${ALL_CREATED}" == "true" && -n "${OIDC_CLIENT_ID}" ]]; then
  warn "The Entra app was not marked deployer-managed, so cleanup retained it."
fi

if [[ "${INCLUDE_CDK_BOOTSTRAP}" == "true" ]]; then
  [[ "${BOOTSTRAP_MANAGED}" == "true" ]] \
    || die "The journal does not prove this deployer created CDKToolkit; refusing to delete a potentially shared stack."
  info "Deleting deployer-created CDKToolkit. This option is intentionally separate because CDK bootstrap may be shared."
  if aws cloudformation describe-stacks --stack-name CDKToolkit >/dev/null 2>&1; then
    aws cloudformation delete-stack --stack-name CDKToolkit
    aws cloudformation wait stack-delete-complete --stack-name CDKToolkit \
      || die "CDKToolkit deletion failed, commonly because its shared asset bucket/repository is not empty."
  fi
fi

deployment_state_record_cleanup "${STATE_FILE}" succeeded "Deployer-owned cloud resources removed" || true

if [[ "${PURGE_LOCAL}" == "true" ]]; then
  ARCHIVE_DIR="${ROOT_DIR}/.cleanup-archive/$(date -u '+%Y%m%dT%H%M%SZ')"
  mkdir -p "${ARCHIVE_DIR}"
  for image_path in "$(state_value '.artifacts.gateway_image')" "$(state_value '.artifacts.admin_image')"; do
    [[ -n "${image_path}" ]] || continue
    if command -v docker >/dev/null 2>&1; then docker image rm "${image_path}" >/dev/null 2>&1 || true; fi
  done
  for generated_file in "${ROOT_DIR}/cdk/gateway.yaml" "${ROOT_DIR}/cdk/claude"; do
    [[ -f "${generated_file}" ]] && mv "${generated_file}" "${ARCHIVE_DIR}/"
  done
  for generated_dir in "${ROOT_DIR}/cdk/cdk.out" "${ROOT_DIR}/cdk/node_modules"; do
    [[ -d "${generated_dir}" && "${generated_dir}" == "${ROOT_DIR}/cdk/"* ]] && rm -rf "${generated_dir}"
  done
  [[ -f "${SUMMARY_FILE}" ]] && mv "${SUMMARY_FILE}" "${ARCHIVE_DIR}/"
  [[ -f "${CONFIG_FILE}" ]] && mv "${CONFIG_FILE}" "${ARCHIVE_DIR}/"
  [[ -f "${STATE_FILE}" ]] && mv "${STATE_FILE}" "${ARCHIVE_DIR}/"
  info "Archived the cleanup journal and recoverable generated files in ${ARCHIVE_DIR}."
fi

printf '\nCleanup complete. Imported VPN/network, DNS zone, certificate, AWS profile and workstation tools were retained.\n'

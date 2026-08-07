#!/usr/bin/env bash
# Delete only resources owned by ClaudeGatewayStack. Imported network resources remain.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
STACK_NAME="ClaudeGatewayStack"

info() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -f "${CONFIG_FILE}" ]] || die "Missing ${CONFIG_FILE}; run deploy.sh or copy .env.example first."
# shellcheck disable=SC1090
source "${CONFIG_FILE}"

for command_name in aws; do
  command -v "${command_name}" >/dev/null 2>&1 || die "Required command not found: ${command_name}"
done

AWS_REGION="${AWS_REGION:-ap-southeast-2}"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE:-}" ]] && export AWS_PROFILE
[[ "${DELETE_ENTRA_APP:-false}" == "true" || "${DELETE_ENTRA_APP:-false}" == "false" ]] \
  || die "DELETE_ENTRA_APP must be exactly true or false."

if ! aws sts get-caller-identity >/dev/null 2>&1; then
  if [[ -n "${AWS_PROFILE:-}" ]]; then
    info "AWS session is missing or expired; starting IAM Identity Center login."
    aws sso login --profile "${AWS_PROFILE}"
  else
    die "AWS authentication is required. Configure a session or set AWS_PROFILE."
  fi
fi

if ! aws cloudformation describe-stacks --stack-name "${STACK_NAME}" >/dev/null 2>&1; then
  die "Stack ${STACK_NAME} does not exist in ${AWS_REGION}."
fi

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
DB_INSTANCE_ID="$(aws cloudformation list-stack-resources --stack-name "${STACK_NAME}" \
  --query "StackResourceSummaries[?ResourceType=='AWS::RDS::DBInstance'].PhysicalResourceId | [0]" \
  --output text)"

if [[ -n "${DB_INSTANCE_ID}" && "${DB_INSTANCE_ID}" != "None" ]]; then
  DB_DELETION_PROTECTION="$(aws rds describe-db-instances --db-instance-identifier "${DB_INSTANCE_ID}" \
    --query 'DBInstances[0].DeletionProtection' --output text)"
  if [[ "${DB_DELETION_PROTECTION}" == "True" || "${DB_DELETION_PROTECTION}" == "true" ]]; then
    die "RDS deletion protection is enabled. Follow docs/teardown.md before deleting the stack."
  fi
fi

printf '\nTeardown summary\n'
printf '  AWS caller:       %s\n' "${CALLER_ARN}"
printf '  AWS account:      %s (%s)\n' "${ACCOUNT_ID}" "${AWS_REGION}"
printf '  Stack:            %s\n' "${STACK_NAME}"
printf '  Existing VPC:     %s (will be retained)\n' "${VPC_ID:-not recorded}"
printf '  Delete Entra app: %s\n\n' "${DELETE_ENTRA_APP:-false}"

if [[ "${NON_INTERACTIVE:-false}" != "true" ]]; then
  read -r -p "Type ${STACK_NAME} to confirm deletion: " confirmation
  [[ "${confirmation}" == "${STACK_NAME}" ]] || die "Teardown cancelled."
fi

info "Deleting ${STACK_NAME}; imported VPC/VPN/DNS/certificate resources are not stack-owned."
aws cloudformation delete-stack --stack-name "${STACK_NAME}"
if ! aws cloudformation wait stack-delete-complete --stack-name "${STACK_NAME}"; then
  aws cloudformation describe-stack-events --stack-name "${STACK_NAME}" \
    --query 'StackEvents[?ResourceStatus==`DELETE_FAILED`].[LogicalResourceId,ResourceStatusReason]' \
    --output table >&2 || true
  die "CloudFormation teardown failed; the failed resources are shown above."
fi

if [[ "${DELETE_ENTRA_APP:-false}" == "true" ]]; then
  [[ -n "${OIDC_CLIENT_ID:-}" ]] || die "OIDC_CLIENT_ID is missing; cannot identify the Entra app."
  command -v az >/dev/null 2>&1 || die "Azure CLI is required to delete the Entra app."
  [[ -n "${ENTRA_TENANT_ID:-}" ]] || die "ENTRA_TENANT_ID is required to delete the Entra app."
  AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
  if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
    info "Starting Microsoft Entra device-code login for tenant ${ENTRA_TENANT_ID}."
    az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
  fi
  az ad app delete --id "${OIDC_CLIENT_ID}"
  info "Deleted the dedicated Entra application ${OIDC_CLIENT_ID}."
else
  info "Retained the Entra application for a future redeployment."
fi

printf '\nTeardown complete. The local .env and all imported network prerequisites were retained.\n'

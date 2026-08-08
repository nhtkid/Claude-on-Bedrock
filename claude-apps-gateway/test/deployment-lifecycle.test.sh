#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-lifecycle-test.XXXXXX")"
cleanup_test() {
  if [[ -d "${TEST_DIR}" && "$(basename "${TEST_DIR}")" == claude-gateway-lifecycle-test.* ]]; then
    rm -rf "${TEST_DIR}"
  fi
}
trap cleanup_test EXIT

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/deployment-state.sh"
STATE_FILE="${TEST_DIR}/state.json"

deployment_state_start "${STATE_FILE}" ClaudeGatewayStack "${TEST_DIR}/.env"
deployment_state_record_local_config "${STATE_FILE}" true
deployment_state_record_aws "${STATE_FILE}" 123456789012 ap-southeast-2 \
  arn:aws:sts::123456789012:assumed-role/Deployer/test company-admin
deployment_state_record_prerequisites "${STATE_FILE}" vpc-test ZTEST arn:aws:acm:test
deployment_state_record_entra "${STATE_FILE}" tenant client app-object sp-object true
deployment_state_record_bootstrap "${STATE_FILE}" true
deployment_state_record_images "${STATE_FILE}" gateway:image admin:image
deployment_state_phase "${STATE_FILE}" cloudformation-full-deploy
deployment_state_finish "${STATE_FILE}" failed "simulated interruption"

jq -e '
  .schema_version == 1 and
  .last_run.status == "failed" and
  .last_run.phase == "cloudformation-full-deploy" and
  .aws.account_id == "123456789012" and
  .prerequisites.vpc_id == "vpc-test" and
  .entra.managed_by_deployer == true and
  .cdk_bootstrap.created_by_deployer == true and
  .local.config_created_by_deployer == true and
  .artifacts.gateway_image == "gateway:image"
' "${STATE_FILE}" >/dev/null

rg -q 'AWS CLI profile.*not an AWS username' "${ROOT_DIR}/deploy.sh"
rg -q 'authenticated as the AWS account root user.*Deployment will continue' "${ROOT_DIR}/deploy.sh"
! rg -q 'root deployment is intentionally blocked' "${ROOT_DIR}/deploy.sh"
rg -q 'aws login --remote' "${ROOT_DIR}/deploy.sh"
rg -q 'export AWS_PAGER=""' "${ROOT_DIR}/deploy.sh"
rg -q 'Tier=application' "${ROOT_DIR}/deploy.sh"
rg -q 'The imported private-network prerequisite is incomplete' "${ROOT_DIR}/deploy.sh"
rg -q -- '--all-created' "${ROOT_DIR}/destroy.sh"
rg -q -- '--dry-run' "${ROOT_DIR}/destroy.sh"
rg -q 'Imported assets:.*retain VPC, VPN, subnets, routes, hosted zone and certificate' "${ROOT_DIR}/destroy.sh"
rg -Fq '[[ -f "${CONFIG_FILE}" ]] && mv "${CONFIG_FILE}"' "${ROOT_DIR}/destroy.sh"

CONFIG_FILE="${TEST_DIR}/missing.env" \
STATE_FILE="${STATE_FILE}" \
SUMMARY_FILE="${TEST_DIR}/summary.json" \
AWS_EC2_METADATA_DISABLED=true \
  "${ROOT_DIR}/scripts/write-deployment-summary.sh" failed >/dev/null
jq -e '
  .deployment_status == "failed" and
  .cloudformation.status == "NOT_FOUND" and
  .imported_prerequisites.vpc_id == "vpc-test" and
  .entra.client_id == "client" and
  .cleanup.command == "./destroy.sh --all-created"
' "${TEST_DIR}/summary.json" >/dev/null

MOCK_BIN="${TEST_DIR}/bin"
mkdir -p "${MOCK_BIN}"
cat > "${MOCK_BIN}/aws" <<'MOCK_AWS'
#!/usr/bin/env bash
if [[ "$1 $2" == "sts get-caller-identity" ]]; then
  if [[ "$*" == *"--query Account"* ]]; then printf '123456789012\n'
  elif [[ "$*" == *"--query Arn"* ]]; then printf 'arn:aws:sts::123456789012:assumed-role/Deployer/test\n'
  else printf '{"Account":"123456789012","Arn":"arn:aws:sts::123456789012:assumed-role/Deployer/test"}\n'
  fi
  exit 0
fi
if [[ "$1 $2" == "cloudformation describe-stacks" ]]; then exit 255; fi
exit 1
MOCK_AWS
chmod +x "${MOCK_BIN}/aws"
CONFIG_FILE="${TEST_DIR}/missing.env" STATE_FILE="${STATE_FILE}" \
  PATH="${MOCK_BIN}:${PATH}" "${ROOT_DIR}/destroy.sh" --all-created --dry-run > "${TEST_DIR}/cleanup-plan.txt"
rg -q 'Gateway stack:.*NOT_FOUND' "${TEST_DIR}/cleanup-plan.txt"
rg -q 'Dedicated Entra:.*delete client' "${TEST_DIR}/cleanup-plan.txt"
rg -q 'Dry run complete; nothing was changed' "${TEST_DIR}/cleanup-plan.txt"

printf 'deployment lifecycle tests passed\n'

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

# A schema-v1 interrupted deployment must migrate without losing old ownership.
printf '%s\n' '{"schema_version":1,"cloudformation":{"stack_name":"ClaudeGatewayStack"},"prerequisites":{"vpc_id":"vpc-old"}}' > "${STATE_FILE}"
deployment_state_merge "${STATE_FILE}" '{}'
jq -e '
  .schema_version == 2 and .prerequisites.vpc_id == "vpc-old" and
  any(.cloudformation.stacks[]; .name == "ClaudeGatewayStack" and .status == "legacy_or_unknown")
' "${STATE_FILE}" >/dev/null

deployment_state_start "${STATE_FILE}" ClaudeGatewayStack "${TEST_DIR}/.env"
deployment_state_record_local_config "${STATE_FILE}" true
deployment_state_record_aws "${STATE_FILE}" 123456789012 ap-southeast-2 \
  arn:aws:sts::123456789012:assumed-role/Deployer/test company-admin
deployment_state_record_entra "${STATE_FILE}" tenant client app-object sp-object true
deployment_state_record_bootstrap "${STATE_FILE}" true
deployment_state_record_images "${STATE_FILE}" gateway:image admin:image
deployment_state_record_stack "${STATE_FILE}" ClaudeGatewayNetworkStack created_by_deployment active
deployment_state_record_stack "${STATE_FILE}" ClaudeGatewayAccessStack created_by_deployment planned
deployment_state_record_resource "${STATE_FILE}" network AWS::EC2::VPC vpc-created \
  created_by_deployment cloudformation:ClaudeGatewayNetworkStack \
  cloudformation_delete_stack:ClaudeGatewayNetworkStack CREATE_COMPLETE ClaudeGatewayNetworkStack
deployment_state_record_resource "${STATE_FILE}" certificate AWS::CertificateManager::Certificate cert-created \
  created_outside_gateway_stack deployer acm_delete_certificate active
deployment_state_record_resource "${STATE_FILE}" network AWS::EC2::VPC vpc-corporate \
  imported_reused operator retain active
deployment_state_phase "${STATE_FILE}" access-stack
deployment_state_finish "${STATE_FILE}" failed 'simulated interruption'

jq -e '
  .schema_version == 2 and .last_run.status == "failed" and
  .last_run.phase == "access-stack" and .aws.account_id == "123456789012" and
  ([.resources[] | .origin] | contains(["created_by_deployment","created_outside_gateway_stack","imported_reused"])) and
  .local.config_created_by_deployer == true and .artifacts.gateway_image == "gateway:image"
' "${STATE_FILE}" >/dev/null

rg -q 'aws login --remote' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q 'export AWS_PAGER=""' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q 'authenticated as the AWS account root user.*Deployment is permitted' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q 'partial-family import is not allowed' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q 'request-public:Request a browser-trusted ACM certificate' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q 'private:No-domain experiment' "${ROOT_DIR}/scripts/deploy-gateway.sh"
rg -q -- '--all-created' "${ROOT_DIR}/destroy.sh"
rg -q -- '--dry-run' "${ROOT_DIR}/destroy.sh"
rg -q 'Imported resources:.*retained' "${ROOT_DIR}/destroy.sh"
rg -q 'sensitive local VPN/private TLS keys were destroyed' "${ROOT_DIR}/destroy.sh"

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
rg -q 'Imported resources:1 retained' "${TEST_DIR}/cleanup-plan.txt"
rg -q 'Dry run complete; nothing was changed' "${TEST_DIR}/cleanup-plan.txt"

CONFIG_FILE="${TEST_DIR}/missing.env" STATE_FILE="${STATE_FILE}" \
SUMMARY_FILE="${TEST_DIR}/summary.json" PATH="${MOCK_BIN}:${PATH}" \
  "${ROOT_DIR}/scripts/write-deployment-summary.sh" failed >/dev/null
jq -e '
  .schema_version == 2 and .deployment_status == "failed" and
  (.ownership.created_by_deployment | length) == 1 and
  (.ownership.created_outside_gateway_stack | length) == 1 and
  (.ownership.imported_reused | length) == 1 and
  .cleanup.command == "./destroy.sh --all-created"
' "${TEST_DIR}/summary.json" >/dev/null

printf 'deployment lifecycle tests passed\n'

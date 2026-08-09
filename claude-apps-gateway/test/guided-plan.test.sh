#!/usr/bin/env bash

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-guided-plan.XXXXXX")"
trap '[[ "${TEST_DIR}" == *claude-gateway-guided-plan.* ]] && rm -rf "${TEST_DIR}"' EXIT
MOCK_BIN="${TEST_DIR}/bin"
mkdir -p "${MOCK_BIN}"

cat > "${MOCK_BIN}/aws" <<'MOCK_AWS'
#!/usr/bin/env bash
if [[ "$1 $2" == 'sts get-caller-identity' ]]; then
  if [[ "$*" == *'--query Account'* ]]; then printf '123456789012\n'
  elif [[ "$*" == *'--query Arn'* ]]; then printf 'arn:aws:sts::123456789012:assumed-role/Deployer/test\n'
  else printf '{"Account":"123456789012","Arn":"arn:aws:sts::123456789012:assumed-role/Deployer/test"}\n'
  fi
  exit 0
fi
if [[ "$1 $2" == 'ec2 describe-availability-zones' ]]; then
  printf 'ap-southeast-2a\tap-southeast-2b\tap-southeast-2c\n'
  exit 0
fi
if [[ "$1 $2" == 'configure list-profiles' ]]; then printf 'demo\n'; exit 0; fi
if [[ "$1 $2" == 'ec2 describe-vpcs' && "$*" == *'--vpc-ids'* ]]; then printf '10.80.0.0/20\n'; exit 0; fi
if [[ "$1 $2" == 'ec2 describe-subnets' && "$*" == *'--subnet-ids'* ]]; then
  if [[ "$*" == *'subnet-endpoint-a'* ]]; then printf 'ap-southeast-2a\n'
  elif [[ "$*" == *'AvailabilityZone'* ]]; then printf 'ap-southeast-2a\tap-southeast-2b\n'
  else printf '{"Subnets":[{"VpcId":"vpc-imported"},{"VpcId":"vpc-imported"},{"VpcId":"vpc-imported"},{"VpcId":"vpc-imported"},{"VpcId":"vpc-imported"},{"VpcId":"vpc-imported"}]}\n'; fi
  exit 0
fi
if [[ "$1 $2" == 'ec2 describe-subnets' ]]; then
  [[ "$*" != *'CidrBlock'* ]] || printf '10.80.15.0/24\n'
  exit 0
fi
if [[ "$1 $2" == 'ec2 describe-route-tables' && "$*" == *'--filters'* ]]; then
  case "$*" in
    *subnet-public-a*) printf 'rtb-public-a\n';; *subnet-public-b*) printf 'rtb-public-b\n';;
    *subnet-app-a*) printf 'rtb-app-a\n';; *subnet-app-b*) printf 'rtb-app-b\n';;
    *subnet-db-a*) printf 'rtb-db-a\n';; *subnet-db-b*) printf 'rtb-db-b\n';; *) printf 'None\n';;
  esac
  exit 0
fi
if [[ "$1 $2" == 'ec2 describe-route-tables' && "$*" == *'--route-table-ids'* ]]; then printf '{"NatGatewayId":"nat-imported"}\n'; exit 0; fi
if [[ "$1 $2" == 'ec2 describe-internet-gateways' ]]; then
  printf '{"InternetGateways":[{"InternetGatewayId":"igw-imported","Attachments":[{"VpcId":"vpc-imported","State":"available"}]}]}\n'; exit 0
fi
if [[ "$1 $2" == 'ec2 describe-nat-gateways' ]]; then printf 'vpc-imported\tavailable\n'; exit 0; fi
if [[ "$1 $2" == 'ec2 describe-client-vpn-endpoints' ]]; then printf '{"ClientVpnEndpoints":[{"VpcId":"vpc-imported","SecurityGroupIds":["sg-0123456789abcdef0"]}]}\n'; exit 0; fi
if [[ "$1 $2" == 'ec2 describe-client-vpn-target-networks' ]]; then
  printf '{"ClientVpnTargetNetworks":[{"TargetNetworkId":"subnet-app-a","AssociationStatus":{"Code":"associated"}}]}\n'; exit 0
fi
if [[ "$1 $2" == 'ec2 describe-vpc-endpoints' ]]; then
  printf '{"VpcEndpoints":['
  endpoint_number=1
  for service in bedrock-runtime secretsmanager ecr.api ecr.dkr logs monitoring ecs; do
    [[ "${endpoint_number}" -eq 1 ]] || printf ','
    printf '{"VpcEndpointId":"vpce-%s","VpcId":"vpc-imported","VpcEndpointType":"Interface","State":"available","PrivateDnsEnabled":true,"SubnetIds":["subnet-endpoint-a"],"Groups":[{"GroupId":"sg-endpoint-shared"}],"ServiceName":"com.amazonaws.ap-southeast-2.%s"}' "${endpoint_number}" "$service"
    endpoint_number=$((endpoint_number + 1))
  done
  printf ',{"VpcEndpointId":"vpce-8","VpcId":"vpc-imported","VpcEndpointType":"Gateway","State":"available","ServiceName":"com.amazonaws.ap-southeast-2.s3"}'
  printf ']}\n'; exit 0
fi
if [[ "$1 $2" == 'ec2 describe-security-groups' ]]; then
  printf '{"SecurityGroups":[{"IpPermissions":[{"IpProtocol":"tcp","FromPort":443,"ToPort":443,"UserIdGroupPairs":[{"GroupId":"sg-endpoint-shared"}]}]}]}\n'; exit 0
fi
if [[ "$1 $2" == 'route53 get-hosted-zone' ]]; then printf '{"HostedZone":{"Config":{"PrivateZone":true},"Name":"corp.internal."},"VPCs":[{"VPCId":"vpc-imported"}]}\n'; exit 0; fi
if [[ "$1 $2" == 'acm describe-certificate' ]]; then
  printf '{"Certificate":{"Status":"ISSUED","DomainName":"gateway.corp.internal","SubjectAlternativeNames":["gateway.corp.internal","admin.corp.internal"]}}\n'; exit 0
fi
if [[ "$1 $2" == 'bedrock get-inference-profile' ]]; then printf '{}\n'; exit 0; fi
printf 'unexpected aws command: %s\n' "$*" >&2
exit 1
MOCK_AWS
cat > "${MOCK_BIN}/az" <<'MOCK_AZ'
#!/usr/bin/env bash
if [[ "$1 $2" == 'account show' ]]; then printf 'tenant-test\n'; exit 0; fi
printf 'unexpected az command: %s\n' "$*" >&2
exit 1
MOCK_AZ
chmod +x "${MOCK_BIN}/aws" "${MOCK_BIN}/az"

cat > "${TEST_DIR}/express.env" <<'ENV'
DEPLOYMENT_MODE=express
AWS_PROFILE=demo
AWS_REGION=ap-southeast-2
GATEWAY_NAME=claude-gateway
ENTRA_TENANT_ID=tenant-test
ALLOWED_EMAIL_DOMAINS=example.com
TLS_MODE=private
VPC_CIDR=10.72.0.0/20
VPN_CLIENT_CIDR=10.73.0.0/22
RETAIN_DATA=false
CLAUDE_VERSION=2.1.218
ENABLED_MODEL_IDS=claude-opus-4-8
ENV

PATH="${MOCK_BIN}:${PATH}" PREREQUISITE_COMMANDS='aws az jq node openssl uuidgen' \
NON_INTERACTIVE=true CONFIG_FILE="${TEST_DIR}/express.env" \
STATE_FILE="${TEST_DIR}/state.json" SUMMARY_FILE="${TEST_DIR}/summary.json" \
  "${ROOT_DIR}/deploy.sh" --plan-only > "${TEST_DIR}/plan.txt"

rg -q 'Mode:.*express.*cost-optimized' "${TEST_DIR}/plan.txt"
rg -q 'Subnet skeleton:.*2 public.*2 application.*2 database' "${TEST_DIR}/plan.txt"
rg -q 'Private access:.*VPN=create.*associations=single' "${TEST_DIR}/plan.txt"
rg -q 'Plan-only validation complete; no cloud resources or Entra objects were written' "${TEST_DIR}/plan.txt"
jq -e '
  .last_run.status == "planned" and .configuration.mode == "express" and
  .configuration.az_count == 2 and .configuration.network_family == "create" and
  .configuration.vpn_family == "create" and .configuration.endpoint_family == "create"
' "${TEST_DIR}/state.json" >/dev/null

cat > "${TEST_DIR}/advanced.env" <<'ENV'
DEPLOYMENT_MODE=advanced
AWS_PROFILE=demo
AWS_REGION=ap-southeast-2
GATEWAY_NAME=claude-gateway
ENTRA_TENANT_ID=tenant-test
ALLOWED_EMAIL_DOMAINS=example.com
NETWORK_MODE=import
AZ_COUNT=2
VPC_ID=vpc-imported
PUBLIC_SUBNET_IDS=subnet-public-a,subnet-public-b
APP_SUBNET_IDS=subnet-app-a,subnet-app-b
DB_SUBNET_IDS=subnet-db-a,subnet-db-b
VPN_MODE=import
CLIENT_VPN_ENDPOINT_ID=cvpn-endpoint-0123456789abcdef0
CLIENT_VPN_SECURITY_GROUP_ID=sg-0123456789abcdef0
ENDPOINT_MODE=import
IMPORTED_ENDPOINT_IDS=vpce-1,vpce-2,vpce-3,vpce-4,vpce-5,vpce-6,vpce-7,vpce-8
TLS_MODE=import
DNS_MODE=import
HOSTED_ZONE_ID=ZPRIVATE012345
CERT_ARN=arn:aws:acm:ap-southeast-2:123456789012:certificate/example
GATEWAY_HOSTNAME=gateway.corp.internal
ADMIN_HOSTNAME=admin.corp.internal
GATEWAY_TASK_COUNT=2
ADMIN_TASK_COUNT=1
RDS_MULTI_AZ=true
RETAIN_DATA=false
CLAUDE_VERSION=2.1.218
ENABLED_MODEL_IDS=claude-opus-4-8
ENV
PATH="${MOCK_BIN}:${PATH}" PREREQUISITE_COMMANDS='aws az jq node openssl uuidgen' \
NON_INTERACTIVE=true CONFIG_FILE="${TEST_DIR}/advanced.env" \
STATE_FILE="${TEST_DIR}/advanced-state.json" SUMMARY_FILE="${TEST_DIR}/advanced-summary.json" \
  "${ROOT_DIR}/deploy.sh" --plan-only > "${TEST_DIR}/advanced-plan.txt"
rg -q 'Mode:.*advanced' "${TEST_DIR}/advanced-plan.txt"
rg -q 'Network families:.*VPC=import.*subnets=import.*egress=import.*2 AZs' "${TEST_DIR}/advanced-plan.txt"
rg -q 'Private access:.*VPN=import' "${TEST_DIR}/advanced-plan.txt"
jq -e '.configuration.mode=="advanced" and .configuration.vpc_family=="import" and
  .configuration.subnet_family=="import" and .configuration.egress_family=="import" and
  .configuration.vpn_family=="import" and .configuration.endpoint_family=="import" and
  .configuration.dns_family=="import" and .configuration.tls_strategy=="import"' \
  "${TEST_DIR}/advanced-state.json" >/dev/null

cat > "${TEST_DIR}/mixed.env" <<'ENV'
DEPLOYMENT_MODE=advanced
AWS_PROFILE=demo
AWS_REGION=ap-southeast-2
GATEWAY_NAME=claude-gateway-mixed
ENTRA_TENANT_ID=tenant-test
ALLOWED_EMAIL_DOMAINS=example.com
VPC_MODE=import
NETWORK_MODE=import
SUBNET_MODE=create
EGRESS_MODE=import
AZ_COUNT=2
VPC_ID=vpc-imported
INTERNET_GATEWAY_ID=igw-imported
IMPORTED_EGRESS_TARGETS=nat-imported
ENDPOINT_MODE=create
ENDPOINT_PLACEMENT=single
TLS_MODE=private
DNS_MODE=create
PRIVATE_ZONE_NAME=claude.internal
GATEWAY_HOSTNAME=gateway.claude.internal
ADMIN_HOSTNAME=admin.claude.internal
GATEWAY_TASK_COUNT=1
ADMIN_TASK_COUNT=1
RDS_MULTI_AZ=false
RETAIN_DATA=false
CLAUDE_VERSION=2.1.218
ENABLED_MODEL_IDS=claude-opus-4-8
ENV
PATH="${MOCK_BIN}:${PATH}" PREREQUISITE_COMMANDS='aws az jq node openssl uuidgen' \
NON_INTERACTIVE=true CONFIG_FILE="${TEST_DIR}/mixed.env" \
STATE_FILE="${TEST_DIR}/mixed-state.json" SUMMARY_FILE="${TEST_DIR}/mixed-summary.json" \
  "${ROOT_DIR}/deploy.sh" --plan-only > "${TEST_DIR}/mixed-plan.txt"
rg -q 'Network families:.*VPC=import.*subnets=create.*egress=import' "${TEST_DIR}/mixed-plan.txt"
jq -e '.configuration.vpc_family=="import" and .configuration.subnet_family=="create" and
  .configuration.egress_family=="import" and .configuration.vpn_family=="create"' \
  "${TEST_DIR}/mixed-state.json" >/dev/null

printf 'guided plan tests passed\n'

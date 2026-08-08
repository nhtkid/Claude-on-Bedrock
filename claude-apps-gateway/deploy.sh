#!/usr/bin/env bash
# Interactive, repeatable deployment for an existing private AWS network.
# Secrets remain in process memory and are written directly to Secrets Manager.

set -euo pipefail

# AWS CLI table output must never open an interactive pager inside the wizard.
export AWS_PAGER=""

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
CDK_DIR="${ROOT_DIR}/cdk"
STATE_FILE="${STATE_FILE:-${ROOT_DIR}/.deployment-state.json}"
SUMMARY_FILE="${SUMMARY_FILE:-${ROOT_DIR}/deployment-summary.json}"
STACK_NAME="ClaudeGatewayStack"
LIFECYCLE_LIB="${ROOT_DIR}/scripts/deployment-state.sh"
SUMMARY_WRITER="${ROOT_DIR}/scripts/write-deployment-summary.sh"

FAILURE_REASON=""
CURRENT_PHASE="workstation-precheck"
DEPLOYMENT_COMPLETE=false
TEMPORARY_RELEASE=""
CONFIG_CREATED_BY_DEPLOYER=false

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { FAILURE_REASON="$*"; printf 'ERROR: %s\n' "$*" >&2; exit 1; }
explain() { printf '\n%s\n' "$*"; }

PREREQUISITE_CHECKER="${ROOT_DIR}/scripts/check-prerequisites.sh"
[[ -f "${PREREQUISITE_CHECKER}" ]] || die "Missing prerequisite checker: ${PREREQUISITE_CHECKER}"
bash "${PREREQUISITE_CHECKER}"

[[ -f "${LIFECYCLE_LIB}" ]] || die "Missing deployment lifecycle helper: ${LIFECYCLE_LIB}"
# shellcheck disable=SC1090
source "${LIFECYCLE_LIB}"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  cp "${ROOT_DIR}/.env.example" "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"
  CONFIG_CREATED_BY_DEPLOYER=true
  info "Created ${CONFIG_FILE}; the wizard will fill non-secret values."
fi

# shellcheck disable=SC1090
source "${CONFIG_FILE}"

deployment_state_start "${STATE_FILE}" "${STACK_NAME}" "${CONFIG_FILE}"
if [[ "${CONFIG_CREATED_BY_DEPLOYER}" == "true" ]]; then
  deployment_state_record_local_config "${STATE_FILE}" true
fi

finish_run() {
  local status=$?
  trap - EXIT INT TERM
  if [[ -n "${TEMPORARY_RELEASE}" && -d "${TEMPORARY_RELEASE}" \
      && "$(basename "${TEMPORARY_RELEASE}")" == claude-gateway-release.* ]]; then
    rm -rf "${TEMPORARY_RELEASE}"
  fi
  if [[ "${DEPLOYMENT_COMPLETE}" == "true" && "${status}" -eq 0 ]]; then
    deployment_state_finish "${STATE_FILE}" succeeded
    CONFIG_FILE="${CONFIG_FILE}" STATE_FILE="${STATE_FILE}" SUMMARY_FILE="${SUMMARY_FILE}" \
      "${SUMMARY_WRITER}" succeeded || true
  else
    [[ -n "${FAILURE_REASON}" ]] || FAILURE_REASON="Deployment stopped during ${CURRENT_PHASE}."
    deployment_state_finish "${STATE_FILE}" failed "${FAILURE_REASON}"
    CONFIG_FILE="${CONFIG_FILE}" STATE_FILE="${STATE_FILE}" SUMMARY_FILE="${SUMMARY_FILE}" \
      "${SUMMARY_WRITER}" failed || true
    printf '\nThe run can be corrected and resumed with ./deploy.sh.\n' >&2
    printf 'To remove everything created by this deployment, run ./destroy.sh --all-created\n' >&2
  fi
  exit "${status}"
}
handle_interrupt() { FAILURE_REASON="Deployment interrupted by the operator during ${CURRENT_PHASE}."; exit 130; }
handle_termination() { FAILURE_REASON="Deployment terminated during ${CURRENT_PHASE}."; exit 143; }
trap finish_run EXIT
trap handle_interrupt INT
trap handle_termination TERM

save_value() {
  local key="$1" value="$2" rendered temporary
  printf -v rendered '%q' "${value}"
  temporary="$(mktemp "${CONFIG_FILE}.XXXXXX")"
  awk -v key="${key}" -v replacement="${key}=${rendered}" '
    BEGIN { found=0 }
    index($0, key "=") == 1 { print replacement; found=1; next }
    { print }
    END { if (!found) print replacement }
  ' "${CONFIG_FILE}" > "${temporary}"
  mv "${temporary}" "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"
}

prompt_required() {
  local variable="$1" label="$2" default_value="${3:-}" help_text="${4:-}" example="${5:-}" current answer
  current="${!variable:-}"
  if [[ -n "${current}" ]]; then
    info "Using ${label}: ${current}"
    return
  fi
  if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then
    die "${variable} is required in ${CONFIG_FILE}"
  fi
  [[ -n "${help_text}" ]] && explain "${help_text}"
  [[ -n "${example}" ]] && printf 'Example: %s\n' "${example}"
  if [[ -n "${default_value}" ]]; then
    read -r -p "${label} [${default_value}]: " answer
    answer="${answer:-${default_value}}"
  else
    read -r -p "${label}: " answer
  fi
  [[ -n "${answer}" ]] || die "${variable} cannot be empty"
  printf -v "${variable}" '%s' "${answer}"
  export "${variable}"
  save_value "${variable}" "${answer}"
}

prompt_optional() {
  local variable="$1" label="$2" help_text="${3:-}" example="${4:-}" default_value="${5:-}" current answer
  current="${!variable:-}"
  if [[ -n "${current}" ]]; then
    info "Using ${label}: ${current}"
    return
  fi
  [[ "${NON_INTERACTIVE:-false}" == "true" ]] && return
  [[ -n "${help_text}" ]] && explain "${help_text}"
  [[ -n "${example}" ]] && printf 'Example: %s\n' "${example}"
  if [[ -n "${default_value}" ]]; then
    read -r -p "${label} [${default_value}] (optional): " answer
    answer="${answer:-${default_value}}"
  else
    read -r -p "${label} (optional; press Return for none): " answer
  fi
  if [[ -n "${answer}" ]]; then
    printf -v "${variable}" '%s' "${answer}"
    export "${variable}"
    save_value "${variable}" "${answer}"
  fi
}

select_aws_profile() {
  local profiles default_profile answer profile
  if [[ -n "${AWS_PROFILE:-}" ]]; then
    info "Using AWS CLI profile from ${CONFIG_FILE}: ${AWS_PROFILE}"
    return
  fi
  profiles="$(aws configure list-profiles 2>/dev/null || true)"
  if [[ -z "${profiles}" ]]; then
    explain "No AWS CLI profile was found. This deployment needs a non-root AWS role with permission to create the documented resources."
    printf 'Recommended: run `aws configure sso` for your organization, then rerun ./deploy.sh.\n'
    die "No AWS CLI profile is configured. Configure a profile with aws configure sso or aws configure, then rerun."
  fi
  explain "Choose an existing AWS CLI profile for the account and deployment role. This is the name shown in ~/.aws/config, not an AWS username or a new name."
  printf 'Detected profiles:\n'
  while IFS= read -r profile; do printf '  - %s\n' "${profile}"; done <<< "${profiles}"
  default_profile="$(printf '%s\n' "${profiles}" | awk '$0=="default"{print;exit}')"
  [[ -n "${default_profile}" ]] || default_profile="$(printf '%s\n' "${profiles}" | head -n 1)"
  if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then
    die "Set AWS_PROFILE in ${CONFIG_FILE}; detected profiles: $(printf '%s' "${profiles}" | tr '\n' ' ')"
  fi
  read -r -p "AWS CLI profile [${default_profile}]: " answer
  AWS_PROFILE="${answer:-${default_profile}}"
  printf '%s\n' "${profiles}" | grep -Fxq "${AWS_PROFILE}" \
    || die "AWS CLI profile '${AWS_PROFILE}' was not found. Available profiles: $(printf '%s' "${profiles}" | tr '\n' ' ')"
  export AWS_PROFILE
  save_value AWS_PROFILE "${AWS_PROFILE}"
}

ensure_aws_session() {
  local login_session
  if aws sts get-caller-identity >/dev/null 2>&1; then return; fi
  login_session="$(aws configure get login_session --profile "${AWS_PROFILE:-default}" 2>/dev/null || true)"
  if [[ -n "${login_session}" ]]; then
    if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then
      die "AWS login session for '${AWS_PROFILE:-default}' is expired. Run: aws login --remote --profile '${AWS_PROFILE:-default}' --region '${AWS_REGION}'"
    fi
    explain "The AWS CLI console-login session for '${AWS_PROFILE:-default}' is expired. A fresh cross-device flow will now print a one-time URL; open it in your preferred browser, sign in, and paste the displayed authorization code back here."
    aws logout --profile "${AWS_PROFILE:-default}" >/dev/null 2>&1 || true
    aws login --remote --profile "${AWS_PROFILE:-default}" --region "${AWS_REGION}"
  fi
  if aws sts get-caller-identity >/dev/null 2>&1; then return; fi
  if [[ -n "${AWS_PROFILE:-}" ]] \
      && { [[ -n "$(aws configure get sso_session --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]] \
        || [[ -n "$(aws configure get sso_start_url --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]]; }; then
    info "The IAM Identity Center session is missing or expired; starting AWS sign-in for ${AWS_PROFILE}."
    aws sso login --profile "${AWS_PROFILE}"
  fi
  aws sts get-caller-identity >/dev/null 2>&1 \
    || die "AWS authentication failed. Sign in to profile '${AWS_PROFILE:-default credential chain}' and rerun ./deploy.sh."
}

confirm() {
  if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then return; fi
  local answer
  read -r -p "$1 [y/N]: " answer
  [[ "${answer}" =~ ^[Yy]$ ]] || die "Deployment cancelled."
}

CURRENT_PHASE="aws-authentication"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
select_aws_profile
prompt_required AWS_REGION "AWS deployment region" "ap-southeast-2" \
  "Provide the AWS Region where the gateway resources and AU Bedrock endpoint will run. This focused baseline currently supports Sydney only." \
  "ap-southeast-2"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE:-}" ]] && export AWS_PROFILE
ensure_aws_session
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
if [[ "${CALLER_ARN}" == *:root ]]; then
  warn "The selected profile is authenticated as the AWS account root user. Deployment will continue for this test environment, but a named administrative role/profile through IAM Identity Center is strongly recommended for reusable or corporate deployments."
fi
deployment_state_record_aws "${STATE_FILE}" "${ACCOUNT_ID}" "${AWS_REGION}" "${CALLER_ARN}" "${AWS_PROFILE:-}"
info "Authenticated to AWS account ${ACCOUNT_ID} as ${CALLER_ARN}."

CURRENT_PHASE="aws-network-prerequisites"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
prompt_required GATEWAY_NAME "resource name prefix" "claude-gateway" \
  "Choose a short lowercase prefix used to name the CloudFormation, ECS, ECR, log and secret resources." \
  "claude-gateway"

VPC_DEFAULT=""
if [[ -z "${VPC_ID:-}" ]]; then
  VPC_CANDIDATES=""
  while IFS= read -r candidate_vpc; do
    [[ -n "${candidate_vpc}" ]] || continue
    app_count="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${candidate_vpc}" "Name=tag:Tier,Values=application" --query 'length(Subnets)' --output text)"
    db_count="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${candidate_vpc}" "Name=tag:Tier,Values=database" --query 'length(Subnets)' --output text)"
    if [[ "${app_count}" -eq 2 && "${db_count}" -eq 2 ]]; then VPC_CANDIDATES+="${candidate_vpc}"$'\n'; fi
  done < <(aws ec2 describe-vpcs --query 'Vpcs[].VpcId' --output text | tr '\t' '\n')
  if [[ "$(printf '%s' "${VPC_CANDIDATES}" | awk 'NF{count++} END{print count+0}')" -eq 1 ]]; then
    VPC_DEFAULT="$(printf '%s' "${VPC_CANDIDATES}" | awk 'NF{print;exit}')"
  fi
fi
if [[ -z "${VPC_ID:-}" && "${NON_INTERACTIVE:-false}" != "true" ]]; then
  explain "Choose the existing VPC that already has private access such as AWS Client VPN. The deployer imports this VPC; it does not delete it during cleanup."
  aws ec2 describe-vpcs --query 'Vpcs[].{VpcId:VpcId,Cidr:CidrBlock,Name:Tags[?Key==`Name`]|[0].Value}' --output table
  [[ -n "${VPC_DEFAULT}" ]] && info "Detected one VPC with exactly two Tier=application and two Tier=database subnets: ${VPC_DEFAULT}"
fi
prompt_required VPC_ID "existing prerequisite VPC ID" "${VPC_DEFAULT}" "Enter the VPC ID containing the private application/database subnets and VPN association. Press Return to accept the detected value when it matches your prerequisite environment." "vpc-0123456789abcdef0"
VPC_CIDR="$(aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null)" \
  || die "VPC ${VPC_ID} was not found in account ${ACCOUNT_ID}, region ${AWS_REGION}."
[[ -n "${VPC_CIDR}" && "${VPC_CIDR}" != "None" ]] || die "Could not read the CIDR for VPC ${VPC_ID}."
save_value VPC_CIDR "${VPC_CIDR}"

effective_route_table() {
  local subnet_id="$1" route_table_id
  route_table_id="$(aws ec2 describe-route-tables \
    --filters "Name=association.subnet-id,Values=${subnet_id}" \
    --query 'RouteTables[0].RouteTableId' --output text)"
  if [[ -z "${route_table_id}" || "${route_table_id}" == "None" ]]; then
    route_table_id="$(aws ec2 describe-route-tables \
      --filters "Name=vpc-id,Values=${VPC_ID}" 'Name=association.main,Values=true' \
      --query 'RouteTables[0].RouteTableId' --output text)"
  fi
  [[ -n "${route_table_id}" && "${route_table_id}" != "None" ]] \
    || die "Could not resolve the effective route table for ${subnet_id}."
  printf '%s' "${route_table_id}"
}

if [[ -z "${APP_SUBNET_IDS:-}" || -z "${DB_SUBNET_IDS:-}" ]]; then
  explain "The gateway needs two private application subnets for ECS/ALB and two separate isolated database subnets for RDS, spanning two Availability Zones."
  aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query 'Subnets[].{SubnetId:SubnetId,AZ:AvailabilityZone,CIDR:CidrBlock,PublicIP:MapPublicIpOnLaunch,Tier:Tags[?Key==`Tier`]|[0].Value,Name:Tags[?Key==`Name`]|[0].Value}' --output table
fi
APP_SUBNET_DEFAULT="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Tier,Values=application" \
  --query 'Subnets[].SubnetId' --output text | tr '\t' ',' )"
DB_SUBNET_DEFAULT="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Tier,Values=database" \
  --query 'Subnets[].SubnetId' --output text | tr '\t' ',' )"
[[ "$(printf '%s' "${APP_SUBNET_DEFAULT}" | awk -F, 'NF{print NF}')" -eq 2 ]] || APP_SUBNET_DEFAULT=""
[[ "$(printf '%s' "${DB_SUBNET_DEFAULT}" | awk -F, 'NF{print NF}')" -eq 2 ]] || DB_SUBNET_DEFAULT=""
prompt_required APP_SUBNET_IDS "two private application subnet IDs (comma-separated)" "${APP_SUBNET_DEFAULT}" \
  "Provide the two subnets where the internal load balancer and ECS tasks will run. Press Return to accept the Tier=application subnets detected above. They require outbound HTTPS to Microsoft Entra through NAT or another managed egress path." \
  "subnet-aaa,subnet-bbb"
prompt_required DB_SUBNET_IDS "two isolated database subnet IDs (comma-separated)" "${DB_SUBNET_DEFAULT}" \
  "Provide two different private subnets for PostgreSQL. Press Return to accept the Tier=database subnets detected above. They must not have an internet default route." \
  "subnet-ccc,subnet-ddd"
APP_SUBNET_IDS="$(printf '%s' "${APP_SUBNET_IDS}" | tr -d '[:space:]')"
DB_SUBNET_IDS="$(printf '%s' "${DB_SUBNET_IDS}" | tr -d '[:space:]')"
IFS=',' read -r -a SELECTED_APP_SUBNETS <<< "${APP_SUBNET_IDS}"
IFS=',' read -r -a SELECTED_DB_SUBNETS <<< "${DB_SUBNET_IDS}"
AVAILABILITY_ZONES="$(aws ec2 describe-subnets \
  --subnet-ids "${SELECTED_APP_SUBNETS[@]}" "${SELECTED_DB_SUBNETS[@]}" \
  --query 'Subnets[].AvailabilityZone' --output text | tr '\t' '\n' | sort -u | paste -sd, -)"
[[ "$(printf '%s' "${AVAILABILITY_ZONES}" | awk -F, '{print NF}')" -eq 2 ]] \
  || die "The four selected subnets must span exactly two Availability Zones."
save_value AVAILABILITY_ZONES "${AVAILABILITY_ZONES}"
info "Derived Availability Zones from the selected subnets: ${AVAILABILITY_ZONES}"
VPN_SG_DEFAULT="$(aws ec2 describe-client-vpn-endpoints \
  --query "ClientVpnEndpoints[?VpcId=='${VPC_ID}'].SecurityGroupIds[]" --output text | tr '\t' '\n' | awk 'NF && !seen[$0]++')"
[[ "$(printf '%s\n' "${VPN_SG_DEFAULT}" | awk 'NF{count++} END{print count+0}')" -eq 1 ]] || VPN_SG_DEFAULT=""
prompt_optional CLIENT_VPN_SECURITY_GROUP_ID "AWS Client VPN security group ID" \
  "Preferred: provide the security group attached to the Client VPN endpoint/associations so the internal ALB accepts VPN traffic without relying on client source addresses. Press Return to accept the detected value." \
  "sg-0123456789abcdef0" "${VPN_SG_DEFAULT}"
if [[ -z "${CLIENT_VPN_SECURITY_GROUP_ID:-}" ]]; then
  prompt_required INGRESS_CIDR "private network ingress CIDR" "" \
    "If you are not using an AWS Client VPN security group, provide the private source CIDR that should reach the internal ALB." \
    "10.20.0.0/16"
fi

PRIVATE_ZONES="$(aws route53 list-hosted-zones-by-vpc --vpc-id "${VPC_ID}" --vpc-region "${AWS_REGION}" \
  --query 'HostedZoneSummaries[].[HostedZoneId,Name]' --output text)"
NETWORK_GAPS=""
for subnet_id in "${SELECTED_APP_SUBNETS[@]}"; do
  prerequisite_route_table="$(effective_route_table "${subnet_id}")"
  prerequisite_default_route="$(aws ec2 describe-route-tables --route-table-ids "${prerequisite_route_table}" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'] | [0]" --output json)"
  if ! printf '%s' "${prerequisite_default_route}" | jq -e \
      '(.NatGatewayId // .TransitGatewayId // .NetworkInterfaceId // .InstanceId // .VpcPeeringConnectionId) != null' >/dev/null; then
    NETWORK_GAPS+=$'\n  - Application subnet '"${subnet_id}"$' has no usable managed IPv4 egress route to Microsoft Entra.'
  fi
done
if [[ -z "${PRIVATE_ZONES}" ]]; then
  NETWORK_GAPS+=$'\n  - No Route 53 private hosted zone is associated with the selected VPC; a matching ACM certificate is also required.'
fi
if [[ -n "${NETWORK_GAPS}" ]]; then
  die "The imported private-network prerequisite is incomplete:${NETWORK_GAPS}
These are prerequisite resources, not leftovers from a failed gateway run. Correct them and rerun; saved answers will be reused."
fi
if [[ -z "${HOSTED_ZONE_ID:-}" ]]; then
  explain "Choose the existing Route 53 private hosted zone associated with ${VPC_ID}. The deployment will create only the gateway and admin alias records inside it."
  printf '%s\n' "${PRIVATE_ZONES}" | awk '{printf "  - %s  %s\n",$1,$2}'
fi
ZONE_COUNT="$(printf '%s\n' "${PRIVATE_ZONES}" | awk 'NF{count++} END{print count+0}')"
ZONE_DEFAULT=""
[[ "${ZONE_COUNT}" -eq 1 ]] && ZONE_DEFAULT="$(printf '%s\n' "${PRIVATE_ZONES}" | awk 'NF{print $1;exit}')"
prompt_required HOSTED_ZONE_ID "Route 53 private hosted-zone ID" "${ZONE_DEFAULT}" \
  "Enter the zone ID shown above. This is not the public DNS zone used for ACM validation." \
  "Z0123456789ABCDEF"
ZONE_JSON="$(aws route53 get-hosted-zone --id "${HOSTED_ZONE_ID}" 2>/dev/null)" \
  || die "Route 53 hosted zone ${HOSTED_ZONE_ID} was not found."
HOSTED_ZONE_NAME="$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Name | rtrimstr(".")')"
ZONE_PRIVATE="$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Config.PrivateZone')"
ZONE_VPC_MATCH="$(printf '%s' "${ZONE_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.VPCs[]? | select(.VPCId==$vpc)] | length')"
[[ "${ZONE_PRIVATE}" == "true" ]] || die "Hosted zone ${HOSTED_ZONE_ID} is not private. Select a private hosted zone."
[[ "${ZONE_VPC_MATCH}" -gt 0 ]] \
  || die "Private hosted zone ${HOSTED_ZONE_ID} is not associated with VPC ${VPC_ID}. Associate it with the selected VPC, then rerun."
save_value HOSTED_ZONE_NAME "${HOSTED_ZONE_NAME}"

prompt_required GATEWAY_HOSTNAME "private gateway hostname" "gateway.${HOSTED_ZONE_NAME}" \
  "Choose the full private DNS name developers will use for Claude login. Enter a hostname only—no https:// prefix. The deployment creates its alias record in the selected private zone." \
  "gateway.${HOSTED_ZONE_NAME}"
prompt_required ADMIN_HOSTNAME "private admin-console hostname" "admin.${HOSTED_ZONE_NAME}" \
  "Choose a different full private DNS name for the administration interface. It will resolve to the same internal load balancer and remain reachable only through the private network." \
  "admin.${HOSTED_ZONE_NAME}"

certificate_json_covers() {
  local certificate_json="$1" hostname="$2" certificate_name prefix suffix
  while IFS= read -r certificate_name; do
    [[ "${certificate_name}" == "${hostname}" ]] && return 0
    if [[ "${certificate_name}" == \*.* ]]; then
      suffix="${certificate_name#*.}"
      if [[ "${hostname}" == *."${suffix}" ]]; then
        prefix="${hostname%.${suffix}}"
        [[ "${prefix}" != *.* ]] && return 0
      fi
    fi
  done < <(printf '%s' "${certificate_json}" | jq -r '.Certificate | [.DomainName, (.SubjectAlternativeNames // [])[]] | .[]')
  return 1
}

ISSUED_CERTS="$(aws acm list-certificates --certificate-statuses ISSUED \
  --query 'CertificateSummaryList[].[CertificateArn,DomainName]' --output text)"
[[ -n "${ISSUED_CERTS}" ]] || die "No issued ACM certificate exists in ${AWS_REGION}. Request or import one that covers ${GATEWAY_HOSTNAME} and ${ADMIN_HOSTNAME}, then rerun."
MATCHING_CERTS=""
while read -r candidate_cert_arn candidate_cert_domain; do
  [[ -n "${candidate_cert_arn}" ]] || continue
  candidate_cert_json="$(aws acm describe-certificate --certificate-arn "${candidate_cert_arn}")"
  if certificate_json_covers "${candidate_cert_json}" "${GATEWAY_HOSTNAME}" \
      && certificate_json_covers "${candidate_cert_json}" "${ADMIN_HOSTNAME}"; then
    MATCHING_CERTS+="${candidate_cert_arn}"$'\t'"${candidate_cert_domain}"$'\n'
  fi
done <<< "${ISSUED_CERTS}"
[[ -n "${MATCHING_CERTS}" ]] \
  || die "No issued ACM certificate in ${AWS_REGION} covers both ${GATEWAY_HOSTNAME} and ${ADMIN_HOSTNAME}. The Client VPN certificate is normally separate. Request/import the required certificate, then rerun."
if [[ -z "${CERT_ARN:-}" ]]; then
  explain "Choose an issued ACM certificate in ${AWS_REGION} that covers both private hostnames. Non-matching certificates, such as a VPN-only certificate, are excluded."
  printf '%s' "${MATCHING_CERTS}" | awk '{printf "  - %s  %s\n",$1,$2}'
fi
CERT_DEFAULT=""
[[ "$(printf '%s' "${MATCHING_CERTS}" | awk 'NF{count++} END{print count+0}')" -eq 1 ]] \
  && CERT_DEFAULT="$(printf '%s' "${MATCHING_CERTS}" | awk 'NF{print $1;exit}')"
prompt_required CERT_ARN "ACM certificate ARN" "${CERT_DEFAULT}" \
  "Provide the ARN of the issued certificate covering both gateway names. The existing VPN certificate normally does not cover these names." \
  "arn:aws:acm:ap-southeast-2:123456789012:certificate/…"

CURRENT_PHASE="entra-configuration"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
prompt_required ENTRA_TENANT_ID "Microsoft Entra tenant ID" "" \
  "Provide the Directory (tenant) ID for the Entra organization whose users will sign in. Find it in Entra admin center > Identity > Overview. This is a GUID, not the tenant name or domain." \
  "00000000-0000-0000-0000-000000000000"
prompt_required ENTRA_APP_NAME "Entra application display name" "Claude Apps Gateway" \
  "Choose the friendly name administrators will see for the dedicated OIDC app registration and enterprise application." \
  "Claude Apps Gateway"
prompt_required ALLOWED_EMAIL_DOMAINS "allowed user email domains (comma-separated)" "" \
  "Only Entra users whose email/login domain matches this list may sign in through the gateway." \
  "example.com"
prompt_optional ENTRA_USER_GROUP_ID "Entra gateway-user group object ID" \
  "Optional but recommended. Provide the Object ID of the Entra group that should receive the ClaudeGateway.User app role." \
  "11111111-1111-1111-1111-111111111111"
prompt_optional ENTRA_ADMIN_GROUP_ID "Entra gateway-administrator group object ID" \
  "Optional but recommended. Provide the Object ID of the Entra group that should receive the ClaudeGateway.Admin app role." \
  "22222222-2222-2222-2222-222222222222"

AWS_REGION="${AWS_REGION:-ap-southeast-2}"
CLAUDE_VERSION="${CLAUDE_VERSION:-2.1.218}"
CREATE_VPC_ENDPOINTS="${CREATE_VPC_ENDPOINTS:-true}"
RETAIN_DATA="${RETAIN_DATA:-false}"
ENABLED_MODEL_IDS="${ENABLED_MODEL_IDS:-claude-opus-4-8,claude-sonnet-5,claude-haiku-4-5}"
ROTATE_OIDC_SECRET="${ROTATE_OIDC_SECRET:-false}"
ENTRA_SECRET_VALIDITY_DAYS="${ENTRA_SECRET_VALIDITY_DAYS:-180}"
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
[[ -n "${AWS_PROFILE:-}" ]] && export AWS_PROFILE

[[ "${AWS_REGION}" == "ap-southeast-2" ]] \
  || die "This AU baseline currently supports AWS_REGION=ap-southeast-2 only."
for boolean_value in "${CREATE_VPC_ENDPOINTS}" "${RETAIN_DATA}" "${ROTATE_OIDC_SECRET}"; do
  [[ "${boolean_value}" == "true" || "${boolean_value}" == "false" ]] \
    || die "Boolean deployment controls must be exactly true or false."
done
[[ "${ENTRA_SECRET_VALIDITY_DAYS}" =~ ^[0-9]+$ ]] \
  && [[ "${ENTRA_SECRET_VALIDITY_DAYS}" -ge 1 && "${ENTRA_SECRET_VALIDITY_DAYS}" -le 730 ]] \
  || die "ENTRA_SECRET_VALIDITY_DAYS must be an integer from 1 to 730."
[[ "${GATEWAY_HOSTNAME}" != "${ADMIN_HOSTNAME}" ]] || die "Gateway and admin hostnames must be different."
[[ "${GATEWAY_NAME}" =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]] \
  || die "GATEWAY_NAME must be 1-63 lowercase letters, numbers, hyphens or underscores."
GUID_PATTERN='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
[[ "${ENTRA_TENANT_ID}" =~ ${GUID_PATTERN} ]] \
  || die "ENTRA_TENANT_ID must be the Directory (tenant) ID in GUID format."
for group_id in "${ENTRA_USER_GROUP_ID:-}" "${ENTRA_ADMIN_GROUP_ID:-}"; do
  [[ -z "${group_id}" || "${group_id}" =~ ${GUID_PATTERN} ]] \
    || die "Entra group object IDs must be GUIDs."
done
for hostname_value in "${GATEWAY_HOSTNAME}" "${ADMIN_HOSTNAME}"; do
  [[ "${hostname_value}" != *://* && "${hostname_value}" == *."${HOSTED_ZONE_NAME%.}" ]] \
    || die "Hostname ${hostname_value} must be a name beneath ${HOSTED_ZONE_NAME%.}, without a URL scheme."
done
IFS=',' read -r -a EMAIL_DOMAIN_ARRAY <<< "${ALLOWED_EMAIL_DOMAINS}"
[[ "${#EMAIL_DOMAIN_ARRAY[@]}" -gt 0 ]] || die "At least one allowed email domain is required."
for email_domain in "${EMAIL_DOMAIN_ARRAY[@]}"; do
  email_domain="$(printf '%s' "${email_domain}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [[ "${email_domain}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ \
      && "${email_domain}" == *.* && "${email_domain}" != *..* ]] \
    || die "Invalid allowed email domain: ${email_domain}"
done

info "Validating the existing AWS network contract."
ACTUAL_VPC_CIDR="$(aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --query 'Vpcs[0].CidrBlock' --output text)"
[[ "${ACTUAL_VPC_CIDR}" == "${VPC_CIDR}" ]] || die "VPC ${VPC_ID} uses ${ACTUAL_VPC_CIDR}, not ${VPC_CIDR}."
VPC_DNS_SUPPORT="$(aws ec2 describe-vpc-attribute --vpc-id "${VPC_ID}" --attribute enableDnsSupport \
  --query 'EnableDnsSupport.Value' --output text)"
VPC_DNS_HOSTNAMES="$(aws ec2 describe-vpc-attribute --vpc-id "${VPC_ID}" --attribute enableDnsHostnames \
  --query 'EnableDnsHostnames.Value' --output text)"
[[ ( "${VPC_DNS_SUPPORT}" == "True" || "${VPC_DNS_SUPPORT}" == "true" ) \
    && ( "${VPC_DNS_HOSTNAMES}" == "True" || "${VPC_DNS_HOSTNAMES}" == "true" ) ]] \
  || die "VPC DNS support and DNS hostnames must both be enabled."

APP_SUBNET_IDS="$(printf '%s' "${APP_SUBNET_IDS}" | tr -d '[:space:]')"
DB_SUBNET_IDS="$(printf '%s' "${DB_SUBNET_IDS}" | tr -d '[:space:]')"
AVAILABILITY_ZONES="$(printf '%s' "${AVAILABILITY_ZONES}" | tr -d '[:space:]')"
APP_SUBNET_ROUTE_TABLE_IDS="$(printf '%s' "${APP_SUBNET_ROUTE_TABLE_IDS:-}" | tr -d '[:space:]')"
IFS=',' read -r -a APP_SUBNET_ARRAY <<< "${APP_SUBNET_IDS}"
IFS=',' read -r -a DB_SUBNET_ARRAY <<< "${DB_SUBNET_IDS}"
IFS=',' read -r -a AZ_ARRAY <<< "${AVAILABILITY_ZONES}"
[[ "${#APP_SUBNET_ARRAY[@]}" -eq 2 ]] || die "Exactly two application subnets are required."
[[ "${#DB_SUBNET_ARRAY[@]}" -eq 2 ]] || die "Exactly two database subnets are required."
[[ "${#AZ_ARRAY[@]}" -eq 2 && "${AZ_ARRAY[0]}" != "${AZ_ARRAY[1]}" ]] \
  || die "Exactly two distinct Availability Zones are required."
[[ "${APP_SUBNET_ARRAY[0]}" != "${APP_SUBNET_ARRAY[1]}" ]] || die "Application subnet IDs must be distinct."
[[ "${DB_SUBNET_ARRAY[0]}" != "${DB_SUBNET_ARRAY[1]}" ]] || die "Database subnet IDs must be distinct."
for app_subnet_id in "${APP_SUBNET_ARRAY[@]}"; do
  for db_subnet_id in "${DB_SUBNET_ARRAY[@]}"; do
    [[ "${app_subnet_id}" != "${db_subnet_id}" ]] || die "Application and database subnets must be separate."
  done
done

APP_AZS=()
DB_AZS=()
for subnet_id in "${APP_SUBNET_ARRAY[@]}" "${DB_SUBNET_ARRAY[@]}"; do
  subnet_vpc="$(aws ec2 describe-subnets --subnet-ids "${subnet_id}" --query 'Subnets[0].VpcId' --output text)"
  [[ "${subnet_vpc}" == "${VPC_ID}" ]] || die "Subnet ${subnet_id} is not in VPC ${VPC_ID}."
  public_ip_on_launch="$(aws ec2 describe-subnets --subnet-ids "${subnet_id}" \
    --query 'Subnets[0].MapPublicIpOnLaunch' --output text)"
  [[ "${public_ip_on_launch}" == "False" || "${public_ip_on_launch}" == "false" ]] \
    || die "Subnet ${subnet_id} maps public IPs on launch; private subnets are required."
done
for subnet_id in "${APP_SUBNET_ARRAY[@]}"; do
  APP_AZS+=( "$(aws ec2 describe-subnets --subnet-ids "${subnet_id}" --query 'Subnets[0].AvailabilityZone' --output text)" )
done
for subnet_id in "${DB_SUBNET_ARRAY[@]}"; do
  DB_AZS+=( "$(aws ec2 describe-subnets --subnet-ids "${subnet_id}" --query 'Subnets[0].AvailabilityZone' --output text)" )
done
[[ "${APP_AZS[0]}" != "${APP_AZS[1]}" ]] || die "Application subnets must span two Availability Zones."
[[ "${DB_AZS[0]}" != "${DB_AZS[1]}" ]] || die "Database subnets must span two Availability Zones."
for actual_az in "${APP_AZS[@]}" "${DB_AZS[@]}"; do
  [[ "${actual_az}" == "${AZ_ARRAY[0]}" || "${actual_az}" == "${AZ_ARRAY[1]}" ]] \
    || die "Subnet Availability Zone ${actual_az} is outside AVAILABILITY_ZONES=${AVAILABILITY_ZONES}."
done

APP_EFFECTIVE_ROUTE_TABLES=()
for subnet_id in "${APP_SUBNET_ARRAY[@]}"; do
  effective_id="$(effective_route_table "${subnet_id}")"
  APP_EFFECTIVE_ROUTE_TABLES+=( "${effective_id}" )
  default_route="$(aws ec2 describe-route-tables --route-table-ids "${effective_id}" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'] | [0]" --output json)"
  printf '%s' "${default_route}" | jq -e \
    '(.NatGatewayId // .TransitGatewayId // .NetworkInterfaceId // .InstanceId // .VpcPeeringConnectionId) != null' >/dev/null \
    || die "Application subnet ${subnet_id} has no usable managed IPv4 egress route. Claude Apps Gateway must reach Microsoft Entra over HTTPS. Add NAT, Transit Gateway, or an approved egress appliance in the network prerequisite, then rerun."
done
for subnet_id in "${DB_SUBNET_ARRAY[@]}"; do
  effective_id="$(effective_route_table "${subnet_id}")"
  default_routes="$(aws ec2 describe-route-tables --route-table-ids "${effective_id}" \
    --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'])" --output text)"
  [[ "${default_routes}" -eq 0 ]] \
    || die "Database subnet ${subnet_id} has an active IPv4 default route; isolated database subnets are required."
done

if [[ "${CREATE_VPC_ENDPOINTS}" == "true" ]]; then
  APP_SUBNET_ROUTE_TABLE_IDS="$(printf '%s\n' "${APP_EFFECTIVE_ROUTE_TABLES[@]}" | awk '!seen[$0]++' | paste -sd, -)"
  save_value APP_SUBNET_ROUTE_TABLE_IDS "${APP_SUBNET_ROUTE_TABLE_IDS}"
  info "Derived application route table IDs: ${APP_SUBNET_ROUTE_TABLE_IDS}"
  IFS=',' read -r -a ROUTE_TABLE_ARRAY <<< "${APP_SUBNET_ROUTE_TABLE_IDS}"
  [[ "${#ROUTE_TABLE_ARRAY[@]}" -ge 1 && "${#ROUTE_TABLE_ARRAY[@]}" -le 2 ]] \
    || die "One or two application route-table IDs are required."
  for route_table_id in "${ROUTE_TABLE_ARRAY[@]}"; do
    route_table_vpc="$(aws ec2 describe-route-tables --route-table-ids "${route_table_id}" \
      --query 'RouteTables[0].VpcId' --output text)"
    [[ "${route_table_vpc}" == "${VPC_ID}" ]] || die "Route table ${route_table_id} is not in VPC ${VPC_ID}."
  done
fi

if [[ -n "${CLIENT_VPN_SECURITY_GROUP_ID:-}" ]]; then
  sg_vpc="$(aws ec2 describe-security-groups --group-ids "${CLIENT_VPN_SECURITY_GROUP_ID}" --query 'SecurityGroups[0].VpcId' --output text)"
  [[ "${sg_vpc}" == "${VPC_ID}" ]] || die "Client VPN security group is not in VPC ${VPC_ID}."
fi
ZONE_JSON="$(aws route53 get-hosted-zone --id "${HOSTED_ZONE_ID}")"
ZONE_PRIVATE="$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Config.PrivateZone')"
ZONE_NAME_ACTUAL="$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Name | rtrimstr(".")')"
ZONE_VPC_MATCH="$(printf '%s' "${ZONE_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.VPCs[]? | select(.VPCId==$vpc)] | length')"
[[ "${ZONE_PRIVATE}" == "true" ]] || die "Hosted zone ${HOSTED_ZONE_ID} is not private."
[[ "${ZONE_NAME_ACTUAL}" == "${HOSTED_ZONE_NAME%.}" ]] \
  || die "Hosted zone name is ${ZONE_NAME_ACTUAL}, not ${HOSTED_ZONE_NAME%.}."
[[ "${ZONE_VPC_MATCH}" -gt 0 ]] || die "Private hosted zone is not associated with VPC ${VPC_ID}."

CERT_JSON="$(aws acm describe-certificate --certificate-arn "${CERT_ARN}")"
CERT_STATUS="$(printf '%s' "${CERT_JSON}" | jq -r '.Certificate.Status')"
[[ "${CERT_STATUS}" == "ISSUED" ]] || die "ACM certificate status is ${CERT_STATUS}, expected ISSUED."

certificate_covers() {
  certificate_json_covers "${CERT_JSON}" "$1"
}
certificate_covers "${GATEWAY_HOSTNAME}" || die "ACM certificate does not cover ${GATEWAY_HOSTNAME}."
certificate_covers "${ADMIN_HOSTNAME}" || die "ACM certificate does not cover ${ADMIN_HOSTNAME}."
deployment_state_record_prerequisites "${STATE_FILE}" "${VPC_ID}" "${HOSTED_ZONE_ID}" "${CERT_ARN}"

profile_for_model() {
  case "$1" in
    claude-opus-4-8) printf '%s' 'au.anthropic.claude-opus-4-8' ;;
    claude-sonnet-5) printf '%s' 'au.anthropic.claude-sonnet-5' ;;
    claude-haiku-4-5) printf '%s' 'au.anthropic.claude-haiku-4-5-20251001-v1:0' ;;
    *) die "Unknown model in ENABLED_MODEL_IDS: $1" ;;
  esac
}
ENABLED_MODEL_IDS="$(printf '%s' "${ENABLED_MODEL_IDS}" | tr -d '[:space:]')"
IFS=',' read -r -a ENABLED_MODEL_ARRAY <<< "${ENABLED_MODEL_IDS}"
[[ "${#ENABLED_MODEL_ARRAY[@]}" -gt 0 ]] || die "At least one model must be enabled."
for model_id in "${ENABLED_MODEL_ARRAY[@]}"; do
  profile_id="$(profile_for_model "${model_id}")"
  aws bedrock get-inference-profile --inference-profile-identifier "${profile_id}" >/dev/null \
    || die "Bedrock inference profile is unavailable in ${AWS_REGION}: ${profile_id}"
done

AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
  info "AWS prerequisites passed. Starting Microsoft Entra device-code login for tenant ${ENTRA_TENANT_ID}."
  az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
fi

printf '\nDeployment summary\n'
printf '  AWS caller:       %s\n' "${CALLER_ARN}"
printf '  AWS account:      %s (%s)\n' "${ACCOUNT_ID}" "${AWS_REGION}"
printf '  Entra tenant:     %s\n' "${ENTRA_TENANT_ID}"
printf '  Existing VPC:     %s (%s)\n' "${VPC_ID}" "${VPC_CIDR}"
printf '  Gateway:          https://%s\n' "${GATEWAY_HOSTNAME}"
printf '  Admin console:    https://%s\n' "${ADMIN_HOSTNAME}"
printf '  Retain data:      %s\n\n' "${RETAIN_DATA}"
confirm "Create/update the Entra application and deploy this AWS environment?"
CURRENT_PHASE="entra-application"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"

OIDC_ISSUER="https://login.microsoftonline.com/${ENTRA_TENANT_ID}/v2.0"
OIDC_CLIENT_SECRET=""
NEEDS_OIDC_SECRET=false
USER_ROLE_VALUE="ClaudeGateway.User"
ADMIN_ROLE_VALUE="ClaudeGateway.Admin"

entra_password_expiry() {
  if date -u "-v+${ENTRA_SECRET_VALIDITY_DAYS}d" '+%Y-%m-%dT%H:%M:%SZ' >/dev/null 2>&1; then
    date -u "-v+${ENTRA_SECRET_VALIDITY_DAYS}d" '+%Y-%m-%dT%H:%M:%SZ'
  else
    date -u -d "+${ENTRA_SECRET_VALIDITY_DAYS} days" '+%Y-%m-%dT%H:%M:%SZ'
  fi
}

create_entra_secret() {
  local response
  response="$(az rest --method POST \
    --uri "https://graph.microsoft.com/v1.0/applications/${ENTRA_APP_OBJECT_ID}/addPassword" \
    --body "$(jq -n --arg expiry "$(entra_password_expiry)" \
      '{passwordCredential:{displayName:"Claude Gateway deployment",endDateTime:$expiry}}')")"
  OIDC_CLIENT_SECRET="$(printf '%s' "${response}" | jq -r '.secretText')"
  [[ -n "${OIDC_CLIENT_SECRET}" && "${OIDC_CLIENT_SECRET}" != "null" ]] \
    || die "Microsoft Graph did not return an OIDC client secret."
}

if [[ -z "${OIDC_CLIENT_ID:-}" ]]; then
  info "Creating the dedicated Microsoft Entra OIDC application."
  USER_ROLE_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  ADMIN_ROLE_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  redirect_uri="https://${GATEWAY_HOSTNAME}/oauth/callback"
  app_response="$(az rest --method POST --uri 'https://graph.microsoft.com/v1.0/applications' \
    --body "$(jq -n \
      --arg name "${ENTRA_APP_NAME}" \
      --arg redirect "${redirect_uri}" \
      --arg run_id "$(jq -r '.last_run.id' "${STATE_FILE}")" \
      --arg user_id "${USER_ROLE_ID}" \
      --arg admin_id "${ADMIN_ROLE_ID}" \
      --arg user_value "${USER_ROLE_VALUE}" \
      --arg admin_value "${ADMIN_ROLE_VALUE}" \
      '{displayName:$name,signInAudience:"AzureADMyOrg",tags:["ClaudeAppsGateway",("DeploymentRun:"+$run_id)],web:{redirectUris:[$redirect]},
        optionalClaims:{idToken:[{name:"email",essential:false}],accessToken:[],saml2Token:[]},appRoles:[
        {allowedMemberTypes:["User"],description:"Use Claude Apps Gateway",displayName:"Gateway user",id:$user_id,isEnabled:true,value:$user_value},
        {allowedMemberTypes:["User"],description:"Administer Claude Apps Gateway",displayName:"Gateway administrator",id:$admin_id,isEnabled:true,value:$admin_value}
      ]}')")"
  OIDC_CLIENT_ID="$(printf '%s' "${app_response}" | jq -r '.appId')"
  ENTRA_APP_OBJECT_ID="$(printf '%s' "${app_response}" | jq -r '.id')"
  ENTRA_APP_MANAGED=true
  save_value OIDC_CLIENT_ID "${OIDC_CLIENT_ID}"
  save_value ENTRA_APP_OBJECT_ID "${ENTRA_APP_OBJECT_ID}"
  save_value ENTRA_APP_MANAGED true
  deployment_state_record_entra "${STATE_FILE}" "${ENTRA_TENANT_ID}" "${OIDC_CLIENT_ID}" "${ENTRA_APP_OBJECT_ID}" "" true

  for attempt in 1 2 3 4 5 6; do
    sp_response="$(az rest --method POST --uri 'https://graph.microsoft.com/v1.0/servicePrincipals' \
      --body "$(jq -n --arg app_id "${OIDC_CLIENT_ID}" '{appId:$app_id}')" 2>/dev/null || true)"
    ENTRA_SERVICE_PRINCIPAL_ID="$(printf '%s' "${sp_response}" | jq -r '.id // empty')"
    [[ -n "${ENTRA_SERVICE_PRINCIPAL_ID}" ]] && break
    sleep 5
  done
  [[ -n "${ENTRA_SERVICE_PRINCIPAL_ID:-}" ]] || die "Entra service principal creation did not converge."
  NEEDS_OIDC_SECRET=true
  save_value ENTRA_SERVICE_PRINCIPAL_ID "${ENTRA_SERVICE_PRINCIPAL_ID}"
  save_value OIDC_SECRET_CONFIGURED false
  deployment_state_record_entra "${STATE_FILE}" "${ENTRA_TENANT_ID}" "${OIDC_CLIENT_ID}" "${ENTRA_APP_OBJECT_ID}" "${ENTRA_SERVICE_PRINCIPAL_ID}" true
else
  info "Using existing Entra application ${OIDC_CLIENT_ID}."
  ENTRA_APP_MANAGED="${ENTRA_APP_MANAGED:-false}"
  [[ "${ENTRA_APP_MANAGED}" == "true" ]] \
    || die "OIDC_CLIENT_ID refers to an Entra app not recorded as deployer-managed. For reversible deployment, clear OIDC_CLIENT_ID and let this wizard create a dedicated app, or explicitly mark a dedicated app ENTRA_APP_MANAGED=true after reviewing cleanup ownership."
  app_response="$(az ad app show --id "${OIDC_CLIENT_ID}" --output json)"
  ENTRA_APP_OBJECT_ID="${ENTRA_APP_OBJECT_ID:-$(printf '%s' "${app_response}" | jq -r '.id')}"
  sp_response="$(az ad sp show --id "${OIDC_CLIENT_ID}" --output json)"
  ENTRA_SERVICE_PRINCIPAL_ID="${ENTRA_SERVICE_PRINCIPAL_ID:-$(printf '%s' "${sp_response}" | jq -r '.id')}"
  [[ -n "${ENTRA_APP_OBJECT_ID}" && "${ENTRA_APP_OBJECT_ID}" != "null" \
      && -n "${ENTRA_SERVICE_PRINCIPAL_ID}" && "${ENTRA_SERVICE_PRINCIPAL_ID}" != "null" ]] \
    || die "Could not resolve the existing Entra application and service principal object IDs."
  deployment_state_record_entra "${STATE_FILE}" "${ENTRA_TENANT_ID}" "${OIDC_CLIENT_ID}" "${ENTRA_APP_OBJECT_ID}" "${ENTRA_SERVICE_PRINCIPAL_ID}" true
  USER_ROLE_ID="$(printf '%s' "${app_response}" | jq -r --arg value "${USER_ROLE_VALUE}" '.appRoles[] | select(.value==$value) | .id')"
  ADMIN_ROLE_ID="$(printf '%s' "${app_response}" | jq -r --arg value "${ADMIN_ROLE_VALUE}" '.appRoles[] | select(.value==$value) | .id')"
  [[ -n "${USER_ROLE_ID}" && -n "${ADMIN_ROLE_ID}" ]] \
    || die "Existing Entra app does not contain the required Gateway user/admin app roles."
  az rest --method PATCH \
    --uri "https://graph.microsoft.com/v1.0/applications/${ENTRA_APP_OBJECT_ID}" \
    --body "$(jq -n --arg redirect "https://${GATEWAY_HOSTNAME}/oauth/callback" \
      '{web:{redirectUris:[$redirect]},optionalClaims:{idToken:[{name:"email",essential:false}],accessToken:[],saml2Token:[]}}')" >/dev/null
  if [[ "${ROTATE_OIDC_SECRET}" == "true" || "${OIDC_SECRET_CONFIGURED:-false}" != "true" ]]; then
    NEEDS_OIDC_SECRET=true
    save_value OIDC_SECRET_CONFIGURED false
  fi
fi

# Enforce assignment even when the operator supplied an existing dedicated app.
az rest --method PATCH \
  --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}" \
  --body '{"appRoleAssignmentRequired":true}' >/dev/null

ensure_role_assignment() {
  local group_id="$1" role_id="$2" assignments
  [[ -n "${group_id}" ]] || return
  assignments="$(az rest --method GET \
    --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}/appRoleAssignedTo?\$select=principalId,appRoleId")"
  if printf '%s' "${assignments}" | jq -e --arg principal "${group_id}" --arg role "${role_id}" \
      '.value[] | select(.principalId==$principal and .appRoleId==$role)' >/dev/null; then
    return
  fi
  az rest --method POST \
    --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}/appRoleAssignedTo" \
    --body "$(jq -n --arg principal "${group_id}" --arg resource "${ENTRA_SERVICE_PRINCIPAL_ID}" --arg role "${role_id}" \
      '{principalId:$principal,resourceId:$resource,appRoleId:$role}')" >/dev/null
}
ensure_role_assignment "${ENTRA_USER_GROUP_ID:-}" "${USER_ROLE_ID}"
ensure_role_assignment "${ENTRA_ADMIN_GROUP_ID:-}" "${ADMIN_ROLE_ID}"
if [[ -z "${ENTRA_USER_GROUP_ID:-}" && -z "${ENTRA_ADMIN_GROUP_ID:-}" ]]; then
  warn "No Entra groups were assigned. Assignment is required, so an Entra admin must assign users/groups before login."
fi

context=(
  -c "region=${AWS_REGION}"
  -c "bedrockRegion=${AWS_REGION}"
  -c "gatewayName=${GATEWAY_NAME}"
  -c "publicUrl=https://${GATEWAY_HOSTNAME}"
  -c "adminPublicUrl=https://${ADMIN_HOSTNAME}"
  -c "zoneName=${HOSTED_ZONE_NAME}"
  -c "zoneId=${HOSTED_ZONE_ID}"
  -c "certArn=${CERT_ARN}"
  -c "vpcId=${VPC_ID}"
  -c "vpcCidr=${VPC_CIDR}"
  -c "availabilityZones=${AVAILABILITY_ZONES}"
  -c "appSubnetIds=${APP_SUBNET_IDS}"
  -c "dbSubnetIds=${DB_SUBNET_IDS}"
  -c "createVpcEndpoints=${CREATE_VPC_ENDPOINTS}"
  -c "retainData=${RETAIN_DATA}"
  -c "enabledModelIds=${ENABLED_MODEL_IDS}"
  -c "adminRole=${ADMIN_ROLE_VALUE}"
  -c "claudeVersion=${CLAUDE_VERSION}"
)
[[ -n "${APP_SUBNET_ROUTE_TABLE_IDS:-}" ]] && context+=( -c "appSubnetRouteTableIds=${APP_SUBNET_ROUTE_TABLE_IDS}" )
[[ -n "${CLIENT_VPN_SECURITY_GROUP_ID:-}" ]] && context+=( -c "ingressSecurityGroupId=${CLIENT_VPN_SECURITY_GROUP_ID}" )
[[ -n "${INGRESS_CIDR:-}" ]] && context+=( -c "ingressCidr=${INGRESS_CIDR}" )

cd "${CDK_DIR}"
npm ci
CURRENT_PHASE="cdk-bootstrap"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
CDK_BOOTSTRAP_EXISTED=false
aws cloudformation describe-stacks --stack-name CDKToolkit >/dev/null 2>&1 && CDK_BOOTSTRAP_EXISTED=true
npx cdk bootstrap "aws://${ACCOUNT_ID}/${AWS_REGION}"
if [[ "${CDK_BOOTSTRAP_EXISTED}" == "false" ]]; then
  deployment_state_record_bootstrap "${STATE_FILE}" true
elif [[ "$(jq -r '.cdk_bootstrap.created_by_deployer // false' "${STATE_FILE}")" != "true" ]]; then
  deployment_state_record_bootstrap "${STATE_FILE}" false
fi
CURRENT_PHASE="cloudformation-bootstrap-pass"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if aws cloudformation describe-stacks --stack-name ClaudeGatewayStack >/dev/null 2>&1; then
  info "Existing stack found; preserving it while new images are built."
else
  info "Creating the two ECR repositories for the first image build."
  npx cdk deploy --require-approval never -c imageReady=false "${context[@]}"
fi

GATEWAY_ECR_URI="$(aws cloudformation describe-stacks --stack-name ClaudeGatewayStack \
  --query "Stacks[0].Outputs[?OutputKey=='GatewayEcrRepositoryUri'].OutputValue" --output text)"
ADMIN_ECR_URI="$(aws cloudformation describe-stacks --stack-name ClaudeGatewayStack \
  --query "Stacks[0].Outputs[?OutputKey=='AdminEcrRepositoryUri'].OutputValue" --output text)"
[[ -n "${GATEWAY_ECR_URI}" && -n "${ADMIN_ECR_URI}" ]] \
  || die "Existing stack is missing the expected ECR outputs; refusing a destructive bootstrap pass."

PUBLIC_URL="https://${GATEWAY_HOSTNAME}" \
AWS_REGION="${AWS_REGION}" \
OIDC_ISSUER="${OIDC_ISSUER}" \
OIDC_CLIENT_ID="${OIDC_CLIENT_ID}" \
ALLOWED_EMAIL_DOMAINS="${ALLOWED_EMAIL_DOMAINS}" \
TEMPLATE="${CDK_DIR}/gateway.yaml.template" \
OUT="${CDK_DIR}/gateway.yaml" \
  "${CDK_DIR}/scripts/stamp-config.sh"

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}';
  else sha256sum "$1" | awk '{print $1}'; fi
}

RELEASES_URL="https://downloads.claude.ai/claude-code-releases"
KEYS_URL="https://downloads.claude.ai/keys/claude-code.asc"
GPG_FINGERPRINT="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
TEMPORARY_RELEASE="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-release.XXXXXX")"
curl -fsSL "${KEYS_URL}" | gpg --import >/dev/null 2>&1
gpg --fingerprint security@anthropic.com 2>/dev/null | tr -d ' ' | grep -qi "${GPG_FINGERPRINT}" \
  || die "Claude Code signing-key fingerprint did not match."
curl -fsSL -o "${TEMPORARY_RELEASE}/manifest.json" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json"
curl -fsSL -o "${TEMPORARY_RELEASE}/manifest.json.sig" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json.sig"
gpg --verify "${TEMPORARY_RELEASE}/manifest.json.sig" "${TEMPORARY_RELEASE}/manifest.json" >/dev/null 2>&1 \
  || die "Claude Code manifest signature verification failed."
EXPECTED_SHA="$(jq -r '.platforms["linux-x64"].checksum' "${TEMPORARY_RELEASE}/manifest.json")"
if [[ ! -f "${CDK_DIR}/claude" || "$(sha256_file "${CDK_DIR}/claude" 2>/dev/null || true)" != "${EXPECTED_SHA}" ]]; then
  curl -fL -o "${CDK_DIR}/claude" "${RELEASES_URL}/${CLAUDE_VERSION}/linux-x64/claude"
fi
[[ "$(sha256_file "${CDK_DIR}/claude")" == "${EXPECTED_SHA}" ]] || die "Claude binary checksum mismatch."

hash_lines() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print substr($1,1,12)}';
  else sha256sum | awk '{print substr($1,1,12)}'; fi
}

GATEWAY_IMAGE_HASH="$(
  for relative in Dockerfile gateway.yaml configure-and-run.go claude; do
    printf '%s %s\n' "${relative}" "$(sha256_file "${CDK_DIR}/${relative}")"
  done | hash_lines
)"
GATEWAY_IMAGE_TAG="${CLAUDE_VERSION}-${GATEWAY_IMAGE_HASH}"
ADMIN_IMAGE_HASH="$(
  {
    printf '%s\n' Dockerfile requirements.txt
    cd "${ROOT_DIR}/admin-console" && find app -type f -print | sort
  } | while IFS= read -r relative; do
    printf '%s %s\n' "${relative}" "$(sha256_file "${ROOT_DIR}/admin-console/${relative}")"
  done | hash_lines
)"
ADMIN_IMAGE_TAG="admin-${ADMIN_IMAGE_HASH}"

GATEWAY_REPOSITORY_NAME="${GATEWAY_ECR_URI#*/}"
ADMIN_REPOSITORY_NAME="${ADMIN_ECR_URI#*/}"
GATEWAY_IMAGE_EXISTS=false
ADMIN_IMAGE_EXISTS=false
aws ecr describe-images --repository-name "${GATEWAY_REPOSITORY_NAME}" \
  --image-ids "imageTag=${GATEWAY_IMAGE_TAG}" >/dev/null 2>&1 && GATEWAY_IMAGE_EXISTS=true
aws ecr describe-images --repository-name "${ADMIN_REPOSITORY_NAME}" \
  --image-ids "imageTag=${ADMIN_IMAGE_TAG}" >/dev/null 2>&1 && ADMIN_IMAGE_EXISTS=true

if [[ "${GATEWAY_IMAGE_EXISTS}" != "true" || "${ADMIN_IMAGE_EXISTS}" != "true" ]]; then
  aws ecr get-login-password \
    | docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
fi
if [[ "${GATEWAY_IMAGE_EXISTS}" != "true" ]]; then
  CURRENT_PHASE="gateway-image-build"
  deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
  docker build --platform=linux/amd64 --provenance=false -t "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}" "${CDK_DIR}"
  docker push "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}"
else
  info "Gateway image ${GATEWAY_IMAGE_TAG} already exists; reusing it."
fi
if [[ "${ADMIN_IMAGE_EXISTS}" != "true" ]]; then
  CURRENT_PHASE="admin-image-build"
  deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
  docker build --platform=linux/amd64 --provenance=false -t "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}" "${ROOT_DIR}/admin-console"
  docker push "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}"
else
  info "Admin image ${ADMIN_IMAGE_TAG} already exists; reusing it."
fi
deployment_state_record_images "${STATE_FILE}" "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}" "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}"

CURRENT_PHASE="cloudformation-full-deploy"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
npx cdk deploy --require-approval never \
  -c imageReady=true \
  -c "imageTag=${GATEWAY_IMAGE_TAG}" \
  -c "adminImageTag=${ADMIN_IMAGE_TAG}" \
  "${context[@]}"

OIDC_SECRET_NAME="$(aws cloudformation describe-stacks --stack-name ClaudeGatewayStack \
  --query "Stacks[0].Outputs[?OutputKey=='OidcSecretName'].OutputValue" --output text)"
BASELINE_TASK_DEFINITION="$(aws cloudformation describe-stacks --stack-name ClaudeGatewayStack \
  --query "Stacks[0].Outputs[?OutputKey=='GatewayTaskDefinitionArn'].OutputValue" --output text)"
if [[ "${NEEDS_OIDC_SECRET}" == "true" ]]; then create_entra_secret; fi
CURRENT_PHASE="oidc-secret-and-service-restart"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ -n "${OIDC_CLIENT_SECRET}" ]]; then
  printf '%s' "${OIDC_CLIENT_SECRET}" \
    | aws secretsmanager put-secret-value --secret-id "${OIDC_SECRET_NAME}" \
        --secret-string file:///dev/stdin >/dev/null
  aws secretsmanager tag-resource --secret-id "${OIDC_SECRET_NAME}" \
    --tags Key=ClaudeGatewayConfigured,Value=true
  save_value OIDC_SECRET_CONFIGURED true
  save_value ROTATE_OIDC_SECRET false
else
  configured="$(aws secretsmanager describe-secret --secret-id "${OIDC_SECRET_NAME}" \
    --query "Tags[?Key=='ClaudeGatewayConfigured'].Value | [0]" --output text)"
  [[ "${configured}" == "true" ]] \
    || die "The existing Entra app has no confirmed AWS secret. Set ROTATE_OIDC_SECRET=true and rerun."
fi

# An admin-console change may have pointed the service at a derived task-definition
# revision. A full redeploy always restores the source-controlled model baseline.
aws ecs update-service --cluster "${GATEWAY_NAME}" --service "${GATEWAY_NAME}" \
  --task-definition "${BASELINE_TASK_DEFINITION}" --force-new-deployment >/dev/null

if [[ "$(basename "${TEMPORARY_RELEASE}")" == claude-gateway-release.* ]]; then
  rm -rf "${TEMPORARY_RELEASE}"
fi
TEMPORARY_RELEASE=""
printf '\nDeployment submitted successfully.\n'
printf 'Gateway:       https://%s\n' "${GATEWAY_HOSTNAME}"
printf 'Admin console: https://%s\n' "${ADMIN_HOSTNAME}"
printf 'OIDC redirect: https://%s/oauth/callback\n' "${GATEWAY_HOSTNAME}"
printf 'Connect through the existing private network before running verification.\n'
CURRENT_PHASE="complete"
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
DEPLOYMENT_COMPLETE=true

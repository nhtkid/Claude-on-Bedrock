#!/usr/bin/env bash
# Guided, resumable Claude Apps Gateway deployment. Cloud writes begin only
# after the operator reviews the resolved AWS/Entra/resource summary.

set -euo pipefail
export AWS_PAGER=""

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
STATE_FILE="${STATE_FILE:-${ROOT_DIR}/.deployment-state.json}"
SUMMARY_FILE="${SUMMARY_FILE:-${ROOT_DIR}/deployment-summary.json}"
CDK_DIR="${ROOT_DIR}/cdk"
NETWORK_STACK='ClaudeGatewayNetworkStack'
ACCESS_STACK='ClaudeGatewayAccessStack'
RUNTIME_STACK='ClaudeGatewayStack'
CURRENT_PHASE='workstation-precheck'
FAILURE_REASON=''
DEPLOYMENT_COMPLETE=false
TEMPORARY_RELEASE=''
CONFIG_CREATED_BY_DEPLOYER=false
VPN_DIR=''
PLAN_ONLY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --plan-only) PLAN_ONLY=true ;;
    -h|--help)
      printf 'Usage: ./deploy.sh [--plan-only]\n'
      printf '  --plan-only  Resolve and validate answers, then stop before cloud writes.\n'
      exit 0 ;;
    *) printf 'ERROR: Unknown option: %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { FAILURE_REASON="$*"; printf 'ERROR: %s\n' "$*" >&2; exit 1; }
explain() { printf '\n%s\n' "$*"; }

bash "${ROOT_DIR}/scripts/check-prerequisites.sh"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/deployment-state.sh"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  cp "${ROOT_DIR}/.env.example" "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"
  CONFIG_CREATED_BY_DEPLOYER=true
  info "Created ${CONFIG_FILE}; only non-secret answers will be saved."
fi
# shellcheck disable=SC1090
source "${CONFIG_FILE}"

deployment_state_start "${STATE_FILE}" "${RUNTIME_STACK}" "${CONFIG_FILE}"
[[ "${CONFIG_CREATED_BY_DEPLOYER}" == true ]] \
  && deployment_state_record_local_config "${STATE_FILE}" true
DEPLOYMENT_ID="${DEPLOYMENT_ID:-$(jq -r '.deployment.id' "${STATE_FILE}")}"

reconcile_tagged_aws_resources() {
  local tagged_json arn
  [[ -n "${ACCOUNT_ID:-}" && -n "${DEPLOYMENT_ID:-}" ]] || return 0
  tagged_json="$(aws resourcegroupstaggingapi get-resources \
    --tag-filters "Key=ClaudeGatewayDeploymentId,Values=${DEPLOYMENT_ID}" \
    --output json 2>/dev/null || true)"
  [[ -n "${tagged_json}" ]] || return 0
  while IFS= read -r arn; do
    deployment_state_record_resource "${STATE_FILE}" reconciliation AWS::TaggedResource "${arn}" \
      created_by_deployment tag_reconciliation delete_owning_cloudformation_stack discovered
  done < <(printf '%s' "${tagged_json}" | jq -r '.ResourceTagMappingList[]?.ResourceARN')
  deployment_state_merge "${STATE_FILE}" "$(jq -n --arg checked "$(deployment_timestamp)" \
    --argjson count "$(printf '%s' "${tagged_json}" | jq '.ResourceTagMappingList|length')" \
    '{reconciliation:{last_checked_at:$checked,tagged_resource_count:$count}}')"
}

finish_run() {
  local status=$?
  trap - EXIT INT TERM
  if [[ -n "${TEMPORARY_RELEASE}" && -d "${TEMPORARY_RELEASE}" \
      && "$(basename "${TEMPORARY_RELEASE}")" == claude-gateway-release.* ]]; then
    rm -rf "${TEMPORARY_RELEASE}"
  fi
  if [[ "${DEPLOYMENT_COMPLETE}" == true && "${status}" -eq 0 ]]; then
    deployment_state_finish "${STATE_FILE}" succeeded
    CONFIG_FILE="${CONFIG_FILE}" STATE_FILE="${STATE_FILE}" SUMMARY_FILE="${SUMMARY_FILE}" \
      "${ROOT_DIR}/scripts/write-deployment-summary.sh" succeeded || true
  else
    [[ -n "${FAILURE_REASON}" ]] || FAILURE_REASON="Deployment stopped during ${CURRENT_PHASE}."
    reconcile_tagged_aws_resources || true
    deployment_state_finish "${STATE_FILE}" failed "${FAILURE_REASON}"
    CONFIG_FILE="${CONFIG_FILE}" STATE_FILE="${STATE_FILE}" SUMMARY_FILE="${SUMMARY_FILE}" \
      "${ROOT_DIR}/scripts/write-deployment-summary.sh" failed || true
    printf '\nCorrect the problem and rerun ./deploy.sh; safe answers will be reused.\n' >&2
    printf 'Exact cleanup command: ./destroy.sh --all-created\n' >&2
  fi
  exit "${status}"
}
trap finish_run EXIT
trap 'FAILURE_REASON="Deployment interrupted during ${CURRENT_PHASE}."; exit 130' INT
trap 'FAILURE_REASON="Deployment terminated during ${CURRENT_PHASE}."; exit 143' TERM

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
  chmod 600 "${temporary}"
  mv "${temporary}" "${CONFIG_FILE}"
}

set_and_save() {
  local variable="$1" value="$2"
  printf -v "${variable}" '%s' "${value}"
  export "${variable?}"
  save_value "${variable}" "${value}"
}

prompt_required() {
  local variable="$1" label="$2" default_value="${3:-}" help_text="${4:-}" example="${5:-}"
  local current answer
  current="${!variable:-}"
  [[ -z "${current}" ]] || { info "Using saved ${label}: ${current}"; return; }
  [[ -z "${help_text}" ]] || explain "${help_text}"
  [[ -z "${example}" ]] || printf 'Example: %s\n' "${example}"
  if [[ "${NON_INTERACTIVE:-false}" == true ]]; then
    [[ -n "${default_value}" ]] || die "${variable} is required in ${CONFIG_FILE}."
    answer="${default_value}"
  elif [[ -n "${default_value}" ]]; then
    read -r -p "${label} [${default_value}]: " answer
    answer="${answer:-${default_value}}"
  else
    read -r -p "${label}: " answer
  fi
  [[ -n "${answer}" ]] || die "${variable} cannot be empty."
  set_and_save "${variable}" "${answer}"
}

prompt_choice() {
  local variable="$1" label="$2" default_value="$3" help_text="$4"; shift 4
  local current answer option index=1 valid=false
  current="${!variable:-}"
  if [[ -n "${current}" ]]; then
    for option in "$@"; do [[ "${current}" == "${option%%:*}" ]] && valid=true; done
    [[ "${valid}" == true ]] || die "Saved ${variable} value '${current}' is unsupported."
    info "Using saved ${label}: ${current}"
    return
  fi
  explain "${help_text}"
  for option in "$@"; do printf '  %s) %s\n' "${index}" "${option#*:}"; index=$((index + 1)); done
  if [[ "${NON_INTERACTIVE:-false}" == true ]]; then answer="${default_value}"
  else read -r -p "${label} [${default_value}]: " answer; answer="${answer:-${default_value}}"; fi
  if [[ "${answer}" =~ ^[0-9]+$ && "${answer}" -ge 1 && "${answer}" -lt "${index}" ]]; then
    option="${!answer}"; answer="${option%%:*}"
  fi
  valid=false
  for option in "$@"; do [[ "${answer}" == "${option%%:*}" ]] && valid=true; done
  [[ "${valid}" == true ]] || die "Unsupported selection '${answer}' for ${label}."
  set_and_save "${variable}" "${answer}"
}

confirm_write() {
  local answer
  [[ "${NON_INTERACTIVE:-false}" != true ]] || return
  read -r -p 'Create the resources shown above? [y/N]: ' answer
  [[ "${answer}" =~ ^[Yy]$ ]] || die 'Deployment cancelled before any resource write.'
}

select_aws_profile() {
  local profiles default_profile profile answer
  [[ -z "${AWS_PROFILE:-}" ]] || { info "Using saved AWS CLI profile: ${AWS_PROFILE}"; return; }
  profiles="$(aws configure list-profiles 2>/dev/null || true)"
  [[ -n "${profiles}" ]] || die 'No AWS CLI profile is configured. Run aws configure sso or aws configure, then rerun.'
  explain 'Choose an AWS CLI profile. This is a profile name, not an AWS username.'
  while IFS= read -r profile; do printf '  - %s\n' "${profile}"; done <<< "${profiles}"
  default_profile="$(printf '%s\n' "${profiles}" | awk '$0=="default"{print;exit}')"
  [[ -n "${default_profile}" ]] || default_profile="$(printf '%s\n' "${profiles}" | head -n 1)"
  [[ "${NON_INTERACTIVE:-false}" != true ]] \
    || die "Set AWS_PROFILE in ${CONFIG_FILE}; detected: $(printf '%s' "${profiles}" | tr '\n' ' ')"
  read -r -p "AWS CLI profile [${default_profile}]: " answer
  AWS_PROFILE="${answer:-${default_profile}}"
  printf '%s\n' "${profiles}" | grep -Fxq "${AWS_PROFILE}" || die "Profile '${AWS_PROFILE}' was not found."
  export AWS_PROFILE
  save_value AWS_PROFILE "${AWS_PROFILE}"
}

ensure_aws_session() {
  local login_session
  aws sts get-caller-identity >/dev/null 2>&1 && return
  login_session="$(aws configure get login_session --profile "${AWS_PROFILE:-default}" 2>/dev/null || true)"
  if [[ -n "${login_session}" ]]; then
    [[ "${NON_INTERACTIVE:-false}" != true ]] \
      || die "Session expired. Run aws login --remote --profile '${AWS_PROFILE:-default}' --region '${AWS_REGION}'."
    aws logout --profile "${AWS_PROFILE:-default}" >/dev/null 2>&1 || true
    aws login --remote --profile "${AWS_PROFILE:-default}" --region "${AWS_REGION}"
  fi
  aws sts get-caller-identity >/dev/null 2>&1 && return
  if [[ -n "${AWS_PROFILE:-}" ]] && { \
      [[ -n "$(aws configure get sso_session --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]] \
      || [[ -n "$(aws configure get sso_start_url --profile "${AWS_PROFILE}" 2>/dev/null || true)" ]]; }; then
    aws sso login --profile "${AWS_PROFILE}"
  fi
  aws sts get-caller-identity >/dev/null 2>&1 || die "AWS authentication failed for '${AWS_PROFILE:-default}'."
}

csv_count() { awk -F, 'NF{print NF;next}{print 0}' <<< "$1"; }

effective_route_table() {
  local vpc_id="$1" subnet_id="$2" route_table_id
  route_table_id="$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=${subnet_id}" \
    --query 'RouteTables[0].RouteTableId' --output text)"
  if [[ -z "${route_table_id}" || "${route_table_id}" == None ]]; then
    route_table_id="$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc_id}" \
      'Name=association.main,Values=true' --query 'RouteTables[0].RouteTableId' --output text)"
  fi
  [[ -n "${route_table_id}" && "${route_table_id}" != None ]] || die "No route table found for ${subnet_id}."
  printf '%s' "${route_table_id}"
}

route_tables_for_csv() {
  local vpc_id="$1" subnet_csv="$2" result='' subnet
  while IFS= read -r subnet; do
    [[ -z "${subnet}" ]] || result+="$(effective_route_table "${vpc_id}" "${subnet}"),"
  done < <(tr ',' '\n' <<< "${subnet_csv}")
  printf '%s' "${result%,}"
}

certificate_json_covers() {
  local certificate_json="$1" hostname="$2" name suffix prefix
  while IFS= read -r name; do
    [[ "${name}" != "${hostname}" ]] || return 0
    if [[ "${name}" == \*.* ]]; then
      suffix="${name#*.}"
      if [[ "${hostname}" == *."${suffix}" ]]; then
        prefix="${hostname%."${suffix}"}"; [[ "${prefix}" == *.* ]] || return 0
      fi
    fi
  done < <(printf '%s' "${certificate_json}" | jq -r \
    '.Certificate.DomainName,.Certificate.SubjectAlternativeNames[]?' | awk 'NF && !seen[$0]++')
  return 1
}

acm_certificate_fingerprint() {
  local certificate_arn="$1"
  aws acm get-certificate --certificate-arn "${certificate_arn}" --output json \
    | jq -r '.Certificate' \
    | openssl x509 -noout -fingerprint -sha256 \
    | sed 's/^sha256 Fingerprint=//;s/^SHA256 Fingerprint=//'
}

local_certificate_fingerprint() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 \
    | sed 's/^sha256 Fingerprint=//;s/^SHA256 Fingerprint=//'
}

acm_certificate_is_owned() {
  local certificate_arn="$1"
  aws acm list-tags-for-certificate --certificate-arn "${certificate_arn}" --output json \
    | jq -e --arg deployment "${DEPLOYMENT_ID}" \
      'any(.Tags[]?; .Key=="ClaudeGatewayDeploymentId" and .Value==$deployment)' >/dev/null
}

security_group_allows_443_from() {
  local security_group_id="$1" source_kind="$2" source_value="$3" security_group_json
  security_group_json="$(aws ec2 describe-security-groups --group-ids "${security_group_id}")" || return 1
  printf '%s' "${security_group_json}" | jq -e \
    --arg kind "${source_kind}" --arg source "${source_value}" '
      .SecurityGroups[0].IpPermissions[]?
      | select(.IpProtocol == "-1" or
          (.IpProtocol == "tcp" and (.FromPort // 0) <= 443 and (.ToPort // 65535) >= 443))
      | if $kind == "group"
        then any(.UserIdGroupPairs[]?; .GroupId == $source)
        else any(.IpRanges[]?; .CidrIp == $source)
        end
    ' >/dev/null
}

validate_egress_target() {
  local target="$1" result
  case "${target}" in
    nat-*)
      result="$(aws ec2 describe-nat-gateways --nat-gateway-ids "${target}" \
        --query 'NatGateways[0].[VpcId,State]' --output text 2>/dev/null || true)"
      [[ "${result}" == "${VPC_ID}"$'\t'available ]] ;;
    tgw-*)
      result="$(aws ec2 describe-transit-gateway-vpc-attachments \
        --filters "Name=vpc-id,Values=${VPC_ID}" "Name=transit-gateway-id,Values=${target}" \
        --query 'TransitGatewayVpcAttachments[0].State' --output text 2>/dev/null || true)"
      [[ "${result}" == available ]] ;;
    eni-*)
      result="$(aws ec2 describe-network-interfaces --network-interface-ids "${target}" \
        --query 'NetworkInterfaces[0].VpcId' --output text 2>/dev/null || true)"
      [[ "${result}" == "${VPC_ID}" ]] ;;
    i-*)
      result="$(aws ec2 describe-instances --instance-ids "${target}" \
        --query 'Reservations[0].Instances[0].VpcId' --output text 2>/dev/null || true)"
      [[ "${result}" == "${VPC_ID}" ]] ;;
    *) return 1 ;;
  esac
}

# CONFIGURATION FLOW
CURRENT_PHASE='guided-mode'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
prompt_choice DEPLOYMENT_MODE 'deployment mode' express \
  'Express is the recommended cost-optimized POC. Advanced exposes complete-family imports and redundancy.' \
  'express:Express — two-AZ skeleton with single-copy cost-bearing components' \
  'advanced:Advanced — complete-family imports and configurable redundancy'
save_value DEPLOYMENT_ID "${DEPLOYMENT_ID}"

CURRENT_PHASE='aws-authentication'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
select_aws_profile
export AWS_PROFILE
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
[[ "${AWS_REGION}" == ap-southeast-2 ]] \
  || die 'This repository currently supports ap-southeast-2 so AU model controls stay aligned.'
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"
ensure_aws_session
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
if [[ "${CALLER_ARN}" == *:root ]]; then
  warn 'The selected profile is authenticated as the AWS account root user. Deployment is permitted for experimentation, but a named administrative role is strongly recommended.'
fi
deployment_state_record_aws "${STATE_FILE}" "${ACCOUNT_ID}" "${AWS_REGION}" "${CALLER_ARN}" "${AWS_PROFILE:-}"
AVAILABLE_AZS="$(aws ec2 describe-availability-zones --filters Name=state,Values=available \
  --query 'AvailabilityZones[].ZoneName' --output text | tr '\t' ',')"
AVAILABLE_AZ_COUNT="$(csv_count "${AVAILABLE_AZS}")"
[[ "${AVAILABLE_AZ_COUNT}" -ge 2 ]] || die "Region ${AWS_REGION} returned fewer than two available AZs."
GATEWAY_NAME="${GATEWAY_NAME:-claude-gateway}"
save_value GATEWAY_NAME "${GATEWAY_NAME}"

CURRENT_PHASE='network-selection'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ "${DEPLOYMENT_MODE}" == express ]]; then
  set_and_save VPC_MODE create; set_and_save SUBNET_MODE create; set_and_save EGRESS_MODE create
  set_and_save NETWORK_MODE create; set_and_save AZ_COUNT 2; set_and_save NAT_MODE single
  VPC_CIDR="${VPC_CIDR:-10.72.0.0/20}"; save_value VPC_CIDR "${VPC_CIDR}"
else
  prompt_required AZ_COUNT 'Availability Zone count' 2 \
    "Choose 2-${AVAILABLE_AZ_COUNT}. ALB and the RDS subnet group require at least two." '2'
  [[ "${AZ_COUNT}" =~ ^[0-9]+$ && "${AZ_COUNT}" -ge 2 && "${AZ_COUNT}" -le "${AVAILABLE_AZ_COUNT}" ]] \
    || die "AZ_COUNT must be between 2 and ${AVAILABLE_AZ_COUNT}."
  VPC_MODE="${VPC_MODE:-${NETWORK_MODE:-}}"
  prompt_choice VPC_MODE 'VPC family' create \
    'Create one dedicated VPC or reuse one complete corporate VPC. Imported VPCs are never tagged or deleted.' \
    'create:Create a dedicated VPC' 'import:Import an existing VPC'
  set_and_save NETWORK_MODE "${VPC_MODE}"
  if [[ "${VPC_MODE}" == create ]]; then
    set_and_save SUBNET_MODE create; set_and_save EGRESS_MODE create
    prompt_required VPC_CIDR 'new VPC IPv4 CIDR' '10.72.0.0/20' \
      'Use a private range that does not overlap the VPN or client networks.' '10.72.0.0/20'
    prompt_choice NAT_MODE 'NAT placement' single \
      'One NAT is cheaper. Per-AZ NAT avoids a cross-AZ egress dependency and adds charges.' \
      'single:One NAT Gateway' 'per-az:One NAT Gateway per selected AZ'
  fi
fi

if [[ "${VPC_MODE}" == import ]]; then
  if [[ -z "${VPC_ID:-}" ]]; then
    # shellcheck disable=SC2016 # AWS JMESPath backticks are literals.
    aws ec2 describe-vpcs --query 'Vpcs[].{VpcId:VpcId,Cidr:CidrBlock,Name:Tags[?Key==`Name`]|[0].Value}' --output table
  fi
  prompt_required VPC_ID 'existing VPC ID' '' 'The VPC is reused and retained; subnet and egress families are selected separately.' 'vpc-0123456789abcdef0'
  VPC_CIDR="$(aws ec2 describe-vpcs --vpc-ids "${VPC_ID}" --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null)" \
    || die "VPC ${VPC_ID} was not found."
  save_value VPC_CIDR "${VPC_CIDR}"
  prompt_choice SUBNET_MODE 'subnet-tier family' import \
    'Import or create all public/application/database members across the selected AZ set. A tier is never split between owners.' \
    'create:Create all three complete subnet tiers' 'import:Import all three complete subnet tiers'
  prompt_choice EGRESS_MODE 'managed-egress family' import \
    'Create a complete NAT family or reuse a complete compatible NAT/transit/appliance family.' \
    'create:Create managed NAT egress' 'import:Import existing managed egress'

  if [[ "${SUBNET_MODE}" == import ]]; then
    # shellcheck disable=SC2016 # AWS JMESPath backticks are literals.
    aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" \
      --query 'Subnets[].{Id:SubnetId,AZ:AvailabilityZone,CIDR:CidrBlock,Tier:Tags[?Key==`Tier`]|[0].Value}' --output table
    for tier in public application database; do
      case "${tier}" in public) variable=PUBLIC_SUBNET_IDS;; application) variable=APP_SUBNET_IDS;; database) variable=DB_SUBNET_IDS;; esac
      default_subnets="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" "Name=tag:Tier,Values=${tier}" \
        --query 'sort_by(Subnets,&AvailabilityZone)[].SubnetId' --output text | tr '\t' ',')"
      [[ "$(csv_count "${default_subnets}")" -eq "${AZ_COUNT}" ]] || default_subnets=''
      prompt_required "${variable}" "${tier} subnet IDs (comma-separated)" "${default_subnets}" \
        "Import one ${tier} subnet in every selected AZ." 'subnet-aaa,subnet-bbb'
      set_and_save "${variable}" "$(printf '%s' "${!variable}" | tr -d '[:space:]')"
      [[ "$(csv_count "${!variable}")" -eq "${AZ_COUNT}" ]] \
        || die "${variable} must contain exactly ${AZ_COUNT} IDs; partial-family import is not allowed."
    done
    IFS=',' read -r -a ALL_SUBNET_ARRAY <<< "${PUBLIC_SUBNET_IDS},${APP_SUBNET_IDS},${DB_SUBNET_IDS}"
    SUBNET_JSON="$(aws ec2 describe-subnets --subnet-ids "${ALL_SUBNET_ARRAY[@]}")" \
      || die 'One or more imported subnets were not found.'
    [[ "$(printf '%s' "${SUBNET_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.Subnets[]|select(.VpcId!=$vpc)]|length')" -eq 0 ]] \
      || die 'Every imported subnet must belong to the selected VPC.'
    AVAILABILITY_ZONES=''
    for variable in PUBLIC_SUBNET_IDS APP_SUBNET_IDS DB_SUBNET_IDS; do
      IFS=',' read -r -a FAMILY_SUBNETS <<< "${!variable}"
      FAMILY_AZS="$(aws ec2 describe-subnets --subnet-ids "${FAMILY_SUBNETS[@]}" \
        --query 'sort_by(Subnets,&AvailabilityZone)[].AvailabilityZone' --output text | tr '\t' ',')"
      if [[ -z "${AVAILABILITY_ZONES}" ]]; then AVAILABILITY_ZONES="${FAMILY_AZS}"
      elif [[ "${FAMILY_AZS}" != "${AVAILABILITY_ZONES}" ]]; then die 'All subnet tiers must cover the same complete AZ set.'; fi
    done
    PUBLIC_SUBNET_ROUTE_TABLE_IDS="$(route_tables_for_csv "${VPC_ID}" "${PUBLIC_SUBNET_IDS}")"
    APP_SUBNET_ROUTE_TABLE_IDS="$(route_tables_for_csv "${VPC_ID}" "${APP_SUBNET_IDS}")"
    DB_SUBNET_ROUTE_TABLE_IDS="$(route_tables_for_csv "${VPC_ID}" "${DB_SUBNET_IDS}")"
    for variable in AVAILABILITY_ZONES PUBLIC_SUBNET_ROUTE_TABLE_IDS APP_SUBNET_ROUTE_TABLE_IDS DB_SUBNET_ROUTE_TABLE_IDS; do
      save_value "${variable}" "${!variable}"
    done
  else
    AVAILABILITY_ZONES="$(tr ',' '\n' <<< "${AVAILABLE_AZS}" | head -n "${AZ_COUNT}" | paste -sd, -)"
    save_value AVAILABILITY_ZONES "${AVAILABILITY_ZONES}"
    prefix="${VPC_CIDR#*/}"
    [[ "${prefix}" =~ ^[0-9]+$ && "${prefix}" -le 20 ]] \
      || die 'Creating all subnet tiers needs an imported VPC CIDR of /20 or larger.'
    EXISTING_SUBNET_CIDRS="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" \
      --query 'Subnets[].CidrBlock' --output text | tr '\t' ',')"
    CREATED_SUBNET_CIDRS="$(node "${ROOT_DIR}/scripts/find-free-subnet-cidrs.js" \
      "${VPC_CIDR}" "$((AZ_COUNT * 3))" "${EXISTING_SUBNET_CIDRS}")" \
      || die 'The imported VPC does not have enough non-overlapping /24 space for all selected subnet tiers.'
    save_value CREATED_SUBNET_CIDRS "${CREATED_SUBNET_CIDRS}"
    INTERNET_GATEWAY_DEFAULT="${INTERNET_GATEWAY_ID:-$(aws ec2 describe-internet-gateways \
      --filters "Name=attachment.vpc-id,Values=${VPC_ID}" --query 'InternetGateways[0].InternetGatewayId' --output text)}"
    [[ "${INTERNET_GATEWAY_DEFAULT}" != None ]] || INTERNET_GATEWAY_DEFAULT=''
    if [[ "${EGRESS_MODE}" == import || -n "${INTERNET_GATEWAY_DEFAULT}" ]]; then
      prompt_required INTERNET_GATEWAY_ID 'existing VPC internet gateway ID' "${INTERNET_GATEWAY_DEFAULT}" \
        'Created public subnets route through this retained VPC internet gateway.' 'igw-0123456789abcdef0'
      IGW_JSON="$(aws ec2 describe-internet-gateways --internet-gateway-ids "${INTERNET_GATEWAY_ID}")"
      [[ "$(printf '%s' "${IGW_JSON}" | jq -r --arg vpc "${VPC_ID}" \
        '[.InternetGateways[0].Attachments[]?|select(.VpcId==$vpc and .State=="available")]|length')" -gt 0 ]] \
        || die 'The selected internet gateway is not attached to the imported VPC.'
    fi
  fi

  if [[ "${EGRESS_MODE}" == create ]]; then
    prompt_choice NAT_MODE 'NAT placement' single \
      'One NAT is cheaper. Per-AZ NAT avoids a cross-AZ egress dependency and adds charges.' \
      'single:One NAT Gateway' 'per-az:One NAT Gateway per selected AZ'
    if [[ "${SUBNET_MODE}" == import ]]; then
      EGRESS_GAPS=''
      required_public_count=1; [[ "${NAT_MODE}" != per-az ]] || required_public_count="${AZ_COUNT}"
      public_index=0
      while IFS= read -r route_table; do
        public_index=$((public_index + 1)); [[ "${public_index}" -le "${required_public_count}" ]] || continue
        public_route="$(aws ec2 describe-route-tables --route-table-ids "${route_table}" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && starts_with(GatewayId,'igw-')]|[0].GatewayId" --output text)"
        [[ -n "${public_route}" && "${public_route}" != None ]] \
          || EGRESS_GAPS+=$'\n  - public route table '"${route_table}"$' has no internet-gateway default route for NAT.'
      done < <(tr ',' '\n' <<< "${PUBLIC_SUBNET_ROUTE_TABLE_IDS}")
      while IFS= read -r route_table; do
        existing_default="$(aws ec2 describe-route-tables --route-table-ids "${route_table}" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active']|[0]" --output json)"
        [[ "${existing_default}" == null || "${existing_default}" == '{}' ]] \
          || EGRESS_GAPS+=$'\n  - application route table '"${route_table}"$' already has a default route; choose imported egress.'
      done < <(tr ',' '\n' <<< "${APP_SUBNET_ROUTE_TABLE_IDS}")
      [[ -z "${EGRESS_GAPS}" ]] || die "The created egress family is incompatible:${EGRESS_GAPS}"
    fi
  else
    IMPORTED_EGRESS_RESOURCES=''; IMPORTED_EGRESS_TARGETS="${IMPORTED_EGRESS_TARGETS:-}"; NETWORK_GAPS=''
    if [[ "${SUBNET_MODE}" == import ]]; then
      while IFS= read -r route_table; do
        route="$(aws ec2 describe-route-tables --route-table-ids "${route_table}" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active']|[0]" --output json)"
        egress_resource="$(printf '%s' "${route}" | jq -r '
          if .NatGatewayId then "AWS::EC2::NatGateway="+.NatGatewayId
          elif .TransitGatewayId then "AWS::EC2::TransitGateway="+.TransitGatewayId
          elif .NetworkInterfaceId then "AWS::EC2::NetworkInterface="+.NetworkInterfaceId
          elif .InstanceId then "AWS::EC2::Instance="+.InstanceId else empty end')"
        if [[ -z "${egress_resource}" ]]; then NETWORK_GAPS+=$'\n  - application route table '"${route_table}"$' has no managed egress path.'
        else IMPORTED_EGRESS_RESOURCES+="${egress_resource},"; IMPORTED_EGRESS_TARGETS+="${egress_resource#*=},"; fi
      done < <(tr ',' '\n' <<< "${APP_SUBNET_ROUTE_TABLE_IDS}")
    else
      prompt_required IMPORTED_EGRESS_TARGETS 'managed-egress target IDs' '' \
        "Provide one shared target or ${AZ_COUNT} per-AZ targets (nat-, tgw-, eni-, or i- IDs)." 'nat-0123456789abcdef0'
      [[ "$(csv_count "${IMPORTED_EGRESS_TARGETS}")" -eq 1 || "$(csv_count "${IMPORTED_EGRESS_TARGETS}")" -eq "${AZ_COUNT}" ]] \
        || die "IMPORTED_EGRESS_TARGETS must contain one or ${AZ_COUNT} complete-family IDs."
      while IFS= read -r target; do
        case "${target}" in nat-*) type=AWS::EC2::NatGateway;; tgw-*) type=AWS::EC2::TransitGateway;;
          eni-*) type=AWS::EC2::NetworkInterface;; i-*) type=AWS::EC2::Instance;;
          *) die "Unsupported managed-egress target ${target}.";; esac
        validate_egress_target "${target}" \
          || die "Managed-egress target ${target} is not available and attached to the imported VPC."
        IMPORTED_EGRESS_RESOURCES+="${type}=${target},"
      done < <(tr ',' '\n' <<< "${IMPORTED_EGRESS_TARGETS}")
    fi
    [[ -z "${NETWORK_GAPS}" ]] || die "The imported egress family is incomplete:${NETWORK_GAPS}"
    IMPORTED_EGRESS_RESOURCES="$(tr ',' '\n' <<< "${IMPORTED_EGRESS_RESOURCES%,}" | awk 'NF && !seen[$0]++' | paste -sd, -)"
    IMPORTED_EGRESS_TARGETS="${IMPORTED_EGRESS_TARGETS%,}"
    save_value IMPORTED_EGRESS_RESOURCES "${IMPORTED_EGRESS_RESOURCES}"
    save_value IMPORTED_EGRESS_TARGETS "${IMPORTED_EGRESS_TARGETS}"
  fi
fi

CURRENT_PHASE='private-access-selection'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ "${DEPLOYMENT_MODE}" == express || "${VPC_MODE}" == create || "${SUBNET_MODE}" == create ]]; then
  set_and_save VPN_MODE create
else
  prompt_choice VPN_MODE 'private-access family' import \
    'Create a mutual-TLS Client VPN or import a complete compatible private-access family.' \
    'create:Create mutual-TLS AWS Client VPN' 'import:Import existing private access'
fi
if [[ "${DEPLOYMENT_MODE}" == express ]]; then
  set_and_save VPN_ASSOCIATION_MODE single
else
  prompt_choice VPN_ASSOCIATION_MODE 'Client VPN associations' single \
    'Single is cheaper. Per-AZ adds redundant target-network associations and hourly charges.' \
    'single:Use one selected application subnet' 'per-az:Use every selected application subnet'
fi
# prompt_choice/set_and_save assigns VPN_MODE dynamically.
# shellcheck disable=SC2153
if [[ "${VPN_MODE}" == create ]]; then
  VPN_CLIENT_CIDR="${VPN_CLIENT_CIDR:-10.73.0.0/22}"; save_value VPN_CLIENT_CIDR "${VPN_CLIENT_CIDR}"
  if [[ "${DEPLOYMENT_MODE}" == advanced ]]; then
    prompt_required VPN_CLIENT_CIDR 'Client VPN address pool' '10.73.0.0/22' \
      'Use a non-overlapping /22 or larger private range.' '10.73.0.0/22'
  fi
else
  if [[ -z "${CLIENT_VPN_ENDPOINT_ID:-}" ]]; then
    aws ec2 describe-client-vpn-endpoints --filters "Name=vpc-id,Values=${VPC_ID}" \
      --query 'ClientVpnEndpoints[].{Id:ClientVpnEndpointId,Status:Status.Code,SecurityGroups:SecurityGroupIds}' --output table
  fi
  prompt_required CLIENT_VPN_ENDPOINT_ID 'existing Client VPN endpoint ID' '' \
    'Import a VPN associated with the selected VPC.' 'cvpn-endpoint-0123456789abcdef0'
  VPN_JSON="$(aws ec2 describe-client-vpn-endpoints --client-vpn-endpoint-ids "${CLIENT_VPN_ENDPOINT_ID}")"
  [[ "$(printf '%s' "${VPN_JSON}" | jq -r '.ClientVpnEndpoints[0].VpcId')" == "${VPC_ID}" ]] \
    || die 'Imported Client VPN is not attached to the selected VPC.'
  VPN_SG_DEFAULT="$(printf '%s' "${VPN_JSON}" | jq -r '.ClientVpnEndpoints[0].SecurityGroupIds[0] // empty')"
  VPN_SG_LIST="$(printf '%s' "${VPN_JSON}" | jq -r '.ClientVpnEndpoints[0].SecurityGroupIds|join(",")')"
  prompt_required CLIENT_VPN_SECURITY_GROUP_ID 'Client VPN security group ID' "${VPN_SG_DEFAULT}" \
    'The internal ALB permits HTTPS from this group.' 'sg-0123456789abcdef0'
  tr ',' '\n' <<< "${VPN_SG_LIST}" | grep -Fxq "${CLIENT_VPN_SECURITY_GROUP_ID}" \
    || die 'The selected Client VPN security group is not attached to that endpoint.'
  VPN_ASSOCIATIONS_JSON="$(aws ec2 describe-client-vpn-target-networks \
    --client-vpn-endpoint-id "${CLIENT_VPN_ENDPOINT_ID}")"
  ASSOCIATED_SUBNETS="$(printf '%s' "${VPN_ASSOCIATIONS_JSON}" | jq -r \
    '[.ClientVpnTargetNetworks[]? | select(.AssociationStatus.Code=="associated") | .TargetNetworkId] | join(",")')"
  if [[ "${VPN_ASSOCIATION_MODE}" == per-az ]]; then
    VPN_GAPS=''
    while IFS= read -r subnet_id; do
      tr ',' '\n' <<< "${ASSOCIATED_SUBNETS}" | grep -Fxq "${subnet_id}" \
        || VPN_GAPS+=$'\n  - missing associated application subnet '"${subnet_id}"
    done < <(tr ',' '\n' <<< "${APP_SUBNET_IDS}")
    [[ -z "${VPN_GAPS}" ]] || die "The imported VPN family is incomplete:${VPN_GAPS}"
  else
    MATCHED_ASSOCIATION=false
    while IFS= read -r subnet_id; do
      tr ',' '\n' <<< "${ASSOCIATED_SUBNETS}" | grep -Fxq "${subnet_id}" && MATCHED_ASSOCIATION=true
    done < <(tr ',' '\n' <<< "${APP_SUBNET_IDS}")
    [[ "${MATCHED_ASSOCIATION}" == true ]] \
      || die 'Imported VPN single-association mode needs one associated selected application subnet.'
  fi
fi

CURRENT_PHASE='endpoint-selection'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ "${DEPLOYMENT_MODE}" == express || "${VPC_MODE}" == create ]]; then
  set_and_save ENDPOINT_MODE create
else
  prompt_choice ENDPOINT_MODE 'AWS service endpoint family' create \
    'Create or import all required endpoints together; individual endpoint mixing is not allowed.' \
    'create:Create all required endpoints' 'import:Import all required endpoints'
fi
if [[ "${DEPLOYMENT_MODE}" == express ]]; then
  set_and_save ENDPOINT_PLACEMENT single
else
  prompt_choice ENDPOINT_PLACEMENT 'interface endpoint placement' single \
    'Single-AZ minimizes endpoint hourly charges; per-AZ improves resilience and adds ENI charges.' \
    'single:Use one selected Availability Zone' 'per-az:Use every selected Availability Zone'
fi
if [[ "${ENDPOINT_MODE}" == create ]]; then
  :
else
  ENDPOINT_DEFAULT="$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=${VPC_ID}" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text | tr '\t' ',')"
  prompt_required IMPORTED_ENDPOINT_IDS 'complete VPC endpoint IDs' "${ENDPOINT_DEFAULT}" \
    'Include Bedrock Runtime, Secrets Manager, ECR API/Docker, Logs, Monitoring, ECS and S3.' 'vpce-aaa,vpce-bbb'
  IFS=',' read -r -a IMPORTED_ENDPOINT_ARRAY <<< "${IMPORTED_ENDPOINT_IDS}"
  ENDPOINT_JSON="$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "${IMPORTED_ENDPOINT_ARRAY[@]}")"
  [[ "$(printf '%s' "${ENDPOINT_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.VpcEndpoints[]|select(.VpcId!=$vpc)]|length')" -eq 0 ]] \
    || die 'Every imported endpoint must belong to the selected VPC.'
  for service_suffix in bedrock-runtime secretsmanager ecr.api ecr.dkr logs monitoring ecs s3; do
    printf '%s' "${ENDPOINT_JSON}" | jq -e --arg suffix ".${service_suffix}" \
      '.VpcEndpoints[]|select(.ServiceName|endswith($suffix))' >/dev/null \
      || die "Imported endpoint family is missing ${service_suffix}."
  done
  ENDPOINT_GAPS=''; ENDPOINT_AZ_SET=''
  while IFS= read -r endpoint_id; do
    endpoint_subnets="$(printf '%s' "${ENDPOINT_JSON}" | jq -r --arg id "${endpoint_id}" \
      '.VpcEndpoints[]|select(.VpcEndpointId==$id)|.SubnetIds|join(",")')"
    IFS=',' read -r -a endpoint_subnet_array <<< "${endpoint_subnets}"
    endpoint_azs="$(aws ec2 describe-subnets --subnet-ids "${endpoint_subnet_array[@]}" \
      --query 'sort_by(Subnets,&AvailabilityZone)[].AvailabilityZone' --output text | tr '\t' ',')"
    if [[ -z "${ENDPOINT_AZ_SET}" ]]; then ENDPOINT_AZ_SET="${endpoint_azs}"
    elif [[ "${endpoint_azs}" != "${ENDPOINT_AZ_SET}" ]]; then
      ENDPOINT_GAPS+=$'\n  - interface endpoints do not use one consistent complete AZ placement set.'
    fi
  done < <(printf '%s' "${ENDPOINT_JSON}" | jq -r \
    '.VpcEndpoints[]|select(.VpcEndpointType=="Interface")|.VpcEndpointId')
  if [[ "${ENDPOINT_PLACEMENT}" == per-az ]]; then
    [[ "${ENDPOINT_AZ_SET}" == "${AVAILABILITY_ZONES}" ]] \
      || ENDPOINT_GAPS+=$'\n  - interface endpoints do not cover every selected Availability Zone.'
  else
    [[ "$(csv_count "${ENDPOINT_AZ_SET}")" -eq 1 ]] \
      || ENDPOINT_GAPS+=$'\n  - single endpoint placement requires exactly one shared Availability Zone.'
    tr ',' '\n' <<< "${AVAILABILITY_ZONES}" | grep -Fxq "${ENDPOINT_AZ_SET}" \
      || ENDPOINT_GAPS+=$'\n  - interface endpoint placement is outside the selected Availability Zone set.'
  fi
  while IFS= read -r endpoint_id; do
    endpoint_state="$(printf '%s' "${ENDPOINT_JSON}" | jq -r --arg id "${endpoint_id}" \
      '.VpcEndpoints[]|select(.VpcEndpointId==$id)|.State')"
    endpoint_private_dns="$(printf '%s' "${ENDPOINT_JSON}" | jq -r --arg id "${endpoint_id}" \
      '.VpcEndpoints[]|select(.VpcEndpointId==$id)|.PrivateDnsEnabled')"
    [[ "${endpoint_state}" == available ]] \
      || ENDPOINT_GAPS+=$'\n  - interface endpoint '"${endpoint_id}"$' is not available.'
    [[ "${endpoint_private_dns}" == true ]] \
      || ENDPOINT_GAPS+=$'\n  - interface endpoint '"${endpoint_id}"$' does not have private DNS enabled.'
  done < <(printf '%s' "${ENDPOINT_JSON}" | jq -r \
    '.VpcEndpoints[]|select(.VpcEndpointType=="Interface")|.VpcEndpointId')

  COMMON_ENDPOINT_SGS="$(printf '%s' "${ENDPOINT_JSON}" | jq -r '
    [.VpcEndpoints[]|select(.VpcEndpointType=="Interface")|[.Groups[].GroupId]] as $sets
    | if ($sets|length)==0 then empty
      else $sets[0][] as $candidate
        | select(all($sets[]; index($candidate))) | $candidate
      end')"
  if [[ -n "${ENDPOINT_CLIENT_SECURITY_GROUP_ID:-}" ]]; then
    printf '%s\n' "${COMMON_ENDPOINT_SGS}" | grep -Fxq "${ENDPOINT_CLIENT_SECURITY_GROUP_ID}" \
      || die 'ENDPOINT_CLIENT_SECURITY_GROUP_ID must already be attached to every imported interface endpoint.'
    security_group_allows_443_from "${ENDPOINT_CLIENT_SECURITY_GROUP_ID}" group \
      "${ENDPOINT_CLIENT_SECURITY_GROUP_ID}" \
      || die 'The imported endpoint client security group needs a self-referencing TCP/443 ingress rule.'
  else
    while IFS= read -r candidate; do
      [[ -n "${candidate}" ]] || continue
      if security_group_allows_443_from "${candidate}" group "${candidate}"; then
        ENDPOINT_CLIENT_SECURITY_GROUP_ID="${candidate}"
        save_value ENDPOINT_CLIENT_SECURITY_GROUP_ID "${ENDPOINT_CLIENT_SECURITY_GROUP_ID}"
        break
      fi
    done <<< "${COMMON_ENDPOINT_SGS}"
  fi
  if [[ -z "${ENDPOINT_CLIENT_SECURITY_GROUP_ID:-}" ]]; then
    while IFS= read -r endpoint_id; do
      endpoint_allows_vpc=false
      while IFS= read -r endpoint_sg; do
        security_group_allows_443_from "${endpoint_sg}" cidr "${VPC_CIDR}" \
          && endpoint_allows_vpc=true
      done < <(printf '%s' "${ENDPOINT_JSON}" | jq -r --arg id "${endpoint_id}" \
        '.VpcEndpoints[]|select(.VpcEndpointId==$id)|.Groups[].GroupId')
      [[ "${endpoint_allows_vpc}" == true ]] \
        || ENDPOINT_GAPS+=$'\n  - interface endpoint '"${endpoint_id}"$' allows neither the VPC CIDR nor a common self-referencing client security group on TCP/443.'
    done < <(printf '%s' "${ENDPOINT_JSON}" | jq -r \
      '.VpcEndpoints[]|select(.VpcEndpointType=="Interface")|.VpcEndpointId')
  fi
  [[ -z "${ENDPOINT_GAPS}" ]] || die "The imported endpoint family is incompatible:${ENDPOINT_GAPS}"
fi

# DNS_TLS_RUNTIME_IDENTITY_FLOW
CURRENT_PHASE='dns-and-certificate-selection'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
prompt_choice TLS_MODE 'gateway/admin TLS strategy' request-public \
  'Gateway/admin TLS is separate from the Client VPN certificates.' \
  'request-public:Request a browser-trusted ACM certificate with controlled public Route 53 DNS' \
  'import:Import an existing issued ACM certificate covering both private hostnames' \
  'private:No-domain experiment — generate a private certificate and show its SHA-256 fingerprint'
if [[ "${TLS_MODE}" == request-public ]]; then
  if [[ -z "${PUBLIC_HOSTED_ZONE_ID:-}" ]]; then
    # shellcheck disable=SC2016 # AWS JMESPath backticks are literals.
    aws route53 list-hosted-zones --query 'HostedZones[?Config.PrivateZone==`false`].{Id:Id,Name:Name}' --output table
  fi
  prompt_required PUBLIC_HOSTED_ZONE_ID 'public Route 53 hosted-zone ID' '' \
    'Used only for ACM validation; gateway/admin records remain private.' 'Z0123456789ABCDEF'
  PUBLIC_HOSTED_ZONE_NAME="$(aws route53 get-hosted-zone --id "${PUBLIC_HOSTED_ZONE_ID}" \
    --query HostedZone.Name --output text | sed 's/\.$//')"
  PUBLIC_ZONE_PRIVATE="$(aws route53 get-hosted-zone --id "${PUBLIC_HOSTED_ZONE_ID}" \
    --query HostedZone.Config.PrivateZone --output text)"
  [[ "${PUBLIC_ZONE_PRIVATE}" == False || "${PUBLIC_ZONE_PRIVATE}" == false ]] \
    || die 'ACM validation zone must be public.'
  save_value PUBLIC_HOSTED_ZONE_NAME "${PUBLIC_HOSTED_ZONE_NAME}"
  PRIVATE_ZONE_DEFAULT="claude.internal.${PUBLIC_HOSTED_ZONE_NAME}"
else PRIVATE_ZONE_DEFAULT='claude.internal'; fi

if [[ "${DEPLOYMENT_MODE}" == express ]]; then set_and_save DNS_MODE create
else
  prompt_choice DNS_MODE 'private DNS family' create \
    'Create a dedicated private zone or import one complete zone. New records/associations are individually owned.' \
    'create:Create a private hosted zone' 'import:Import a private hosted zone'
fi
if [[ "${DNS_MODE}" == import ]]; then
  # shellcheck disable=SC2016 # AWS JMESPath backticks are literals.
  [[ -n "${HOSTED_ZONE_ID:-}" ]] || aws route53 list-hosted-zones \
    --query 'HostedZones[?Config.PrivateZone==`true`].{Id:Id,Name:Name}' --output table
  prompt_required HOSTED_ZONE_ID 'private hosted-zone ID' '' 'Import the complete private DNS zone.' 'ZPRIVATE012345'
  ZONE_JSON="$(aws route53 get-hosted-zone --id "${HOSTED_ZONE_ID}")"
  [[ "$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Config.PrivateZone')" == true ]] \
    || die 'Selected hosted zone is not private.'
  PRIVATE_ZONE_NAME="$(printf '%s' "${ZONE_JSON}" | jq -r '.HostedZone.Name|rtrimstr(".")')"
  save_value PRIVATE_ZONE_NAME "${PRIVATE_ZONE_NAME}"
  if [[ "${VPC_MODE}" == import ]]; then
    [[ "$(printf '%s' "${ZONE_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.VPCs[]?|select(.VPCId==$vpc)]|length')" -gt 0 ]] \
      || die 'Imported private zone is not associated with the imported VPC.'
  fi
else
  prompt_required PRIVATE_ZONE_NAME 'private DNS zone name' "${PRIVATE_ZONE_DEFAULT}" \
    'Trusted TLS should use a private subdomain of the controlled public zone.' \
    "claude.internal.${PUBLIC_HOSTED_ZONE_NAME:-example.com}"
fi
GATEWAY_HOSTNAME="${GATEWAY_HOSTNAME:-gateway.${PRIVATE_ZONE_NAME}}"
ADMIN_HOSTNAME="${ADMIN_HOSTNAME:-admin.${PRIVATE_ZONE_NAME}}"
if [[ "${DEPLOYMENT_MODE}" == advanced ]]; then
  prompt_required GATEWAY_HOSTNAME 'private gateway hostname' "gateway.${PRIVATE_ZONE_NAME}" \
    'Hostname only; it must be inside the private zone.' "gateway.${PRIVATE_ZONE_NAME}"
  prompt_required ADMIN_HOSTNAME 'private admin hostname' "admin.${PRIVATE_ZONE_NAME}" \
    'Use a different hostname inside the same private zone.' "admin.${PRIVATE_ZONE_NAME}"
else
  save_value GATEWAY_HOSTNAME "${GATEWAY_HOSTNAME}"; save_value ADMIN_HOSTNAME "${ADMIN_HOSTNAME}"
fi
[[ "${GATEWAY_HOSTNAME}" == *."${PRIVATE_ZONE_NAME}" \
    && "${ADMIN_HOSTNAME}" == *."${PRIVATE_ZONE_NAME}" && "${GATEWAY_HOSTNAME}" != "${ADMIN_HOSTNAME}" ]] \
  || die 'Gateway/admin must be different hostnames inside the private zone.'
if [[ "${TLS_MODE}" == request-public ]]; then
  [[ "${GATEWAY_HOSTNAME}" == *."${PUBLIC_HOSTED_ZONE_NAME}" \
      && "${ADMIN_HOSTNAME}" == *."${PUBLIC_HOSTED_ZONE_NAME}" ]] \
    || die 'Browser-trusted ACM hostnames must be descendants of the controlled public Route 53 zone.'
fi
if [[ "${TLS_MODE}" == import ]]; then
  [[ -n "${CERT_ARN:-}" ]] || aws acm list-certificates --certificate-statuses ISSUED \
    --query 'CertificateSummaryList[].{Arn:CertificateArn,Domain:DomainName}' --output table
  prompt_required CERT_ARN 'issued ACM certificate ARN' '' \
    'It must be in ap-southeast-2 and cover both private hostnames.' \
    "arn:aws:acm:${AWS_REGION}:${ACCOUNT_ID}:certificate/uuid"
  CERT_JSON="$(aws acm describe-certificate --certificate-arn "${CERT_ARN}")"
  [[ "$(printf '%s' "${CERT_JSON}" | jq -r '.Certificate.Status')" == ISSUED ]] \
    || die 'Imported certificate is not ISSUED.'
  certificate_json_covers "${CERT_JSON}" "${GATEWAY_HOSTNAME}" || die "Certificate does not cover ${GATEWAY_HOSTNAME}."
  certificate_json_covers "${CERT_JSON}" "${ADMIN_HOSTNAME}" || die "Certificate does not cover ${ADMIN_HOSTNAME}."
fi

CURRENT_PHASE='runtime-selection'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ "${DEPLOYMENT_MODE}" == express ]]; then
  set_and_save GATEWAY_TASK_COUNT 1; set_and_save ADMIN_TASK_COUNT 1; set_and_save RDS_MULTI_AZ false
else
  prompt_required GATEWAY_TASK_COUNT 'gateway task count' 2 'Use 1 for a POC or 2+ for redundancy.' '2'
  prompt_required ADMIN_TASK_COUNT 'admin task count' 1 'The private admin UI normally needs one task.' '1'
  prompt_choice RDS_MULTI_AZ 'RDS availability' false \
    'Single-AZ costs less; Multi-AZ adds a synchronous standby and database cost.' \
    'false:Single-AZ PostgreSQL' 'true:Multi-AZ PostgreSQL'
fi
[[ "${GATEWAY_TASK_COUNT}" =~ ^[0-9]+$ && "${GATEWAY_TASK_COUNT}" -ge 1 \
    && "${ADMIN_TASK_COUNT}" =~ ^[0-9]+$ && "${ADMIN_TASK_COUNT}" -ge 1 ]] \
  || die 'Gateway/admin task counts must be positive integers.'

CURRENT_PHASE='entra-authentication'
deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
prompt_required ENTRA_TENANT_ID 'Microsoft Entra tenant ID' '' \
  'Gateway users authenticate with Entra OIDC and never need AWS credentials.' '00000000-0000-0000-0000-000000000000'
prompt_required ALLOWED_EMAIL_DOMAINS 'allowed Entra email domain(s)' '' \
  'Comma-separated verified email domains.' 'contoso.com'
AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
  az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
fi
ENTRA_TENANT_ACTUAL="$(az account show --query tenantId --output tsv)"
[[ "${ENTRA_TENANT_ACTUAL}" == "${ENTRA_TENANT_ID}" ]] \
  || die "Azure CLI authenticated tenant ${ENTRA_TENANT_ACTUAL}, expected ${ENTRA_TENANT_ID}."
RETAIN_DATA="${RETAIN_DATA:-false}"; CLAUDE_VERSION="${CLAUDE_VERSION:-2.1.218}"
ENABLED_MODEL_IDS="${ENABLED_MODEL_IDS:-claude-opus-4-8,claude-sonnet-5,claude-haiku-4-5}"
save_value RETAIN_DATA "${RETAIN_DATA}"; save_value CLAUDE_VERSION "${CLAUDE_VERSION}"
save_value ENABLED_MODEL_IDS "${ENABLED_MODEL_IDS}"
profile_for_model() {
  case "$1" in
    claude-opus-4-8) printf '%s' 'au.anthropic.claude-opus-4-8' ;;
    claude-sonnet-5) printf '%s' 'au.anthropic.claude-sonnet-5' ;;
    claude-haiku-4-5) printf '%s' 'au.anthropic.claude-haiku-4-5-20251001-v1:0' ;;
    *) die "Unknown ENABLED_MODEL_IDS value: $1" ;;
  esac
}
IFS=',' read -r -a ENABLED_MODEL_ARRAY <<< "$(printf '%s' "${ENABLED_MODEL_IDS}" | tr -d '[:space:]')"
[[ "${#ENABLED_MODEL_ARRAY[@]}" -gt 0 ]] || die 'At least one AU model must be enabled.'
MODEL_GAPS=''
for model_id in "${ENABLED_MODEL_ARRAY[@]}"; do
  profile_id="$(profile_for_model "${model_id}")"
  aws bedrock get-inference-profile --inference-profile-identifier "${profile_id}" >/dev/null 2>&1 \
    || MODEL_GAPS+=$'\n  - unavailable or unreadable profile: '"${profile_id}"
done
[[ -z "${MODEL_GAPS}" ]] || die "Bedrock AU model preflight failed:${MODEL_GAPS}"
deployment_state_merge "${STATE_FILE}" "$(jq -n --arg mode "${DEPLOYMENT_MODE}" \
  --arg vpc "${VPC_MODE}" --arg subnets "${SUBNET_MODE}" --arg egress "${EGRESS_MODE}" \
  --arg vpn "${VPN_MODE}" --arg endpoints "${ENDPOINT_MODE}" \
  --arg dns "${DNS_MODE}" --arg tls "${TLS_MODE}" --argjson az "${AZ_COUNT}" \
  '{configuration:{mode:$mode,az_count:$az,vpc_family:$vpc,subnet_family:$subnets,
    egress_family:$egress,network_family:$vpc,vpn_family:$vpn,
    endpoint_family:$endpoints,dns_family:$dns,tls_strategy:$tls}}')"

printf '\nResolved deployment — no resource writes have occurred\n'
printf '  Mode:              %s%s\n' "${DEPLOYMENT_MODE}" "$([[ "${DEPLOYMENT_MODE}" == express ]] && printf ' (cost-optimized, not highly available)')"
printf '  AWS account:       %s (%s)\n  AWS caller:        %s\n' "${ACCOUNT_ID}" "${AWS_REGION}" "${CALLER_ARN}"
printf '  Entra tenant:      %s\n' "${ENTRA_TENANT_ACTUAL}"
printf '  Network families:  VPC=%s, subnets=%s, egress=%s (%s AZs, NAT=%s)\n' \
  "${VPC_MODE}" "${SUBNET_MODE}" "${EGRESS_MODE}" "${AZ_COUNT}" "${NAT_MODE:-imported}"
printf '  Subnet skeleton:   %s public + %s application + %s database\n' "${AZ_COUNT}" "${AZ_COUNT}" "${AZ_COUNT}"
printf '  Private access:    VPN=%s, associations=%s\n' "${VPN_MODE}" "${VPN_ASSOCIATION_MODE:-imported}"
printf '  AWS endpoints:     %s, placement=%s\n' "${ENDPOINT_MODE}" "${ENDPOINT_PLACEMENT:-imported}"
printf '  Private DNS/TLS:   %s (%s), TLS=%s\n' "${DNS_MODE}" "${PRIVATE_ZONE_NAME}" "${TLS_MODE}"
printf '  Runtime:           gateway=%s, admin=%s, RDS Multi-AZ=%s\n' \
  "${GATEWAY_TASK_COUNT}" "${ADMIN_TASK_COUNT}" "${RDS_MULTI_AZ}"
printf '  Entra OIDC app:    %s\n' "$([[ -n "${OIDC_CLIENT_ID:-}" ]] \
  && printf 'reuse %s without changing imported app settings' "${OIDC_CLIENT_ID}" \
  || printf 'create %s' "${ENTRA_APP_NAME:-Claude Apps Gateway}")"
printf '  Entra assignments: user=%s, admin=%s (created only when missing)\n' \
  "${ENTRA_USER_GROUP_ID:-none}" "${ENTRA_ADMIN_GROUP_ID:-none}"
printf '  Gateway:           https://%s\n  Admin:             https://%s\n' "${GATEWAY_HOSTNAME}" "${ADMIN_HOSTNAME}"
printf '  Cleanup:           ./destroy.sh --all-created\n'
printf '\nCost warning: NAT, Client VPN associations, interface endpoints, Fargate and RDS incur charges while provisioned.\n'
if [[ "${PLAN_ONLY}" == true ]]; then
  deployment_state_finish "${STATE_FILE}" planned
  CONFIG_FILE="${CONFIG_FILE}" STATE_FILE="${STATE_FILE}" SUMMARY_FILE="${SUMMARY_FILE}" \
    "${ROOT_DIR}/scripts/write-deployment-summary.sh" planned || true
  trap - EXIT INT TERM
  info 'Plan-only validation complete; no cloud resources or Entra objects were written.'
  exit 0
fi
confirm_write

# MUTATION_FLOW
CURRENT_PHASE='ownership-journal'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if [[ "${VPC_MODE}" == import ]]; then
  deployment_state_record_resource "${STATE_FILE}" network AWS::EC2::VPC "${VPC_ID}" imported_reused operator retain active
fi
if [[ "${SUBNET_MODE}" == import ]]; then
  for pair in "public:${PUBLIC_SUBNET_IDS}" "application:${APP_SUBNET_IDS}" "database:${DB_SUBNET_IDS}"; do
    while IFS= read -r id; do deployment_state_record_resource "${STATE_FILE}" "${pair%%:*}" AWS::EC2::Subnet \
      "${id}" imported_reused operator retain active; done < <(tr ',' '\n' <<< "${pair#*:}")
  done
  while IFS= read -r id; do deployment_state_record_resource "${STATE_FILE}" egress AWS::EC2::RouteTable \
    "${id}" imported_reused operator retain active; done < <(printf '%s,%s,%s' \
      "${PUBLIC_SUBNET_ROUTE_TABLE_IDS}" "${APP_SUBNET_ROUTE_TABLE_IDS}" "${DB_SUBNET_ROUTE_TABLE_IDS}" \
      | tr ',' '\n' | awk 'NF && !seen[$0]++')
fi
if [[ "${EGRESS_MODE}" == import ]]; then
  while IFS='=' read -r resource_type id; do
    deployment_state_record_resource "${STATE_FILE}" egress "${resource_type}" "${id}" \
      imported_reused operator retain active
  done < <(tr ',' '\n' <<< "${IMPORTED_EGRESS_RESOURCES:-}")
  [[ -z "${INTERNET_GATEWAY_ID:-}" ]] || deployment_state_record_resource "${STATE_FILE}" \
    egress AWS::EC2::InternetGateway "${INTERNET_GATEWAY_ID}" imported_reused operator retain active
fi
if [[ "${VPN_MODE}" == import ]]; then
  deployment_state_record_resource "${STATE_FILE}" vpn AWS::EC2::ClientVpnEndpoint "${CLIENT_VPN_ENDPOINT_ID}" imported_reused operator retain active
  deployment_state_record_resource "${STATE_FILE}" vpn AWS::EC2::SecurityGroup "${CLIENT_VPN_SECURITY_GROUP_ID}" imported_reused operator retain active
fi
if [[ "${ENDPOINT_MODE}" == import ]]; then
  while IFS= read -r id; do deployment_state_record_resource "${STATE_FILE}" endpoints AWS::EC2::VPCEndpoint \
    "${id}" imported_reused operator retain active; done < <(tr ',' '\n' <<< "${IMPORTED_ENDPOINT_IDS}")
  [[ -z "${ENDPOINT_CLIENT_SECURITY_GROUP_ID:-}" ]] || deployment_state_record_resource \
    "${STATE_FILE}" endpoints AWS::EC2::SecurityGroup "${ENDPOINT_CLIENT_SECURITY_GROUP_ID}" \
    imported_reused operator retain active
fi
[[ "${DNS_MODE}" != import ]] || deployment_state_record_resource "${STATE_FILE}" dns AWS::Route53::HostedZone \
  "${HOSTED_ZONE_ID}" imported_reused operator retain active
[[ "${TLS_MODE}" != import ]] || deployment_state_record_resource "${STATE_FILE}" tls AWS::CertificateManager::Certificate \
  "${CERT_ARN}" imported_reused operator retain active

VPN_DIR="${ROOT_DIR}/.vpn/${DEPLOYMENT_ID}"
if [[ "${VPN_MODE}" == create ]]; then
  CURRENT_PHASE='vpn-certificate-import'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
  VPN_SERVER_CERTIFICATE_VALID=false; VPN_CLIENT_CERTIFICATE_VALID=false
  [[ -z "${VPN_SERVER_CERTIFICATE_ARN:-}" ]] \
    || ! aws acm describe-certificate --certificate-arn "${VPN_SERVER_CERTIFICATE_ARN}" >/dev/null 2>&1 \
    || VPN_SERVER_CERTIFICATE_VALID=true
  [[ -z "${VPN_CLIENT_CERTIFICATE_ARN:-}" ]] \
    || ! aws acm describe-certificate --certificate-arn "${VPN_CLIENT_CERTIFICATE_ARN}" >/dev/null 2>&1 \
    || VPN_CLIENT_CERTIFICATE_VALID=true
  if [[ "${VPN_SERVER_CERTIFICATE_VALID}" == true || "${VPN_CLIENT_CERTIFICATE_VALID}" == true ]]; then
    for material in vpn-ca.crt vpn-ca.key vpn-server.crt vpn-server.key vpn-client.crt vpn-client.key; do
      [[ -s "${VPN_DIR}/${material}" ]] \
        || die "Existing Client VPN certificates cannot be paired with missing local ${material}. Run ./destroy.sh --all-created before creating a new mutual-TLS identity."
    done
    [[ "${VPN_SERVER_CERTIFICATE_VALID}" != true ]] \
      || acm_certificate_is_owned "${VPN_SERVER_CERTIFICATE_ARN}" \
      || die 'Saved Client VPN server certificate is not tagged as owned by this deployment.'
    [[ "${VPN_CLIENT_CERTIFICATE_VALID}" != true ]] \
      || acm_certificate_is_owned "${VPN_CLIENT_CERTIFICATE_ARN}" \
      || die 'Saved Client VPN client-root certificate is not tagged as owned by this deployment.'
  else
    "${ROOT_DIR}/scripts/generate-vpn-material.sh" "${VPN_DIR}" "${GATEWAY_NAME}-vpn.local"
  fi
  if [[ "${VPN_SERVER_CERTIFICATE_VALID}" == true ]]; then
    [[ "$(acm_certificate_fingerprint "${VPN_SERVER_CERTIFICATE_ARN}")" \
        == "$(local_certificate_fingerprint "${VPN_DIR}/vpn-server.crt")" ]] \
      || die 'Saved Client VPN server certificate ARN does not match the local generated identity.'
  else
    VPN_SERVER_CERTIFICATE_ARN="$(aws acm import-certificate --certificate "fileb://${VPN_DIR}/vpn-server.crt" \
      --private-key "fileb://${VPN_DIR}/vpn-server.key" --certificate-chain "fileb://${VPN_DIR}/vpn-ca.crt" \
      --tags Key=ClaudeGatewayDeploymentId,Value="${DEPLOYMENT_ID}" --query CertificateArn --output text)"
    save_value VPN_SERVER_CERTIFICATE_ARN "${VPN_SERVER_CERTIFICATE_ARN}"
  fi
  deployment_state_record_resource "${STATE_FILE}" vpn_certificate AWS::CertificateManager::Certificate \
    "${VPN_SERVER_CERTIFICATE_ARN}" created_outside_gateway_stack deployer acm_delete_certificate active
  if [[ "${VPN_CLIENT_CERTIFICATE_VALID}" == true ]]; then
    [[ "$(acm_certificate_fingerprint "${VPN_CLIENT_CERTIFICATE_ARN}")" \
        == "$(local_certificate_fingerprint "${VPN_DIR}/vpn-ca.crt")" ]] \
      || die 'Saved Client VPN client-root certificate ARN does not match the local generated CA.'
  else
    VPN_CLIENT_CERTIFICATE_ARN="$(aws acm import-certificate --certificate "fileb://${VPN_DIR}/vpn-ca.crt" \
      --private-key "fileb://${VPN_DIR}/vpn-ca.key" \
      --tags Key=ClaudeGatewayDeploymentId,Value="${DEPLOYMENT_ID}" --query CertificateArn --output text)"
    save_value VPN_CLIENT_CERTIFICATE_ARN "${VPN_CLIENT_CERTIFICATE_ARN}"
  fi
  deployment_state_record_resource "${STATE_FILE}" vpn_certificate AWS::CertificateManager::Certificate \
    "${VPN_CLIENT_CERTIFICATE_ARN}" created_outside_gateway_stack deployer acm_delete_certificate active
fi
if [[ "${TLS_MODE}" == private ]]; then
  CURRENT_PHASE='private-gateway-certificate-import'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
  if [[ -n "${CERT_ARN:-}" ]] && aws acm describe-certificate --certificate-arn "${CERT_ARN}" >/dev/null 2>&1; then
    acm_certificate_is_owned "${CERT_ARN}" \
      || die 'Saved private gateway certificate is not tagged as owned by this deployment; choose TLS import instead.'
    PRIVATE_CERT_SHA256="$(acm_certificate_fingerprint "${CERT_ARN}")"
    if [[ -s "${VPN_DIR}/gateway-tls/gateway-server.crt" ]]; then
      [[ "${PRIVATE_CERT_SHA256}" == "$(local_certificate_fingerprint "${VPN_DIR}/gateway-tls/gateway-server.crt")" ]] \
        || die 'Saved private gateway certificate ARN does not match the local trust material.'
    else
      mkdir -p "${VPN_DIR}/gateway-tls"
      aws acm get-certificate --certificate-arn "${CERT_ARN}" --output json \
        | jq -r '.CertificateChain // empty' > "${VPN_DIR}/gateway-tls/gateway-ca.crt"
      chmod 600 "${VPN_DIR}/gateway-tls/gateway-ca.crt"
    fi
  else
    PRIVATE_CERT_SHA256="$("${ROOT_DIR}/scripts/generate-private-tls.sh" "${VPN_DIR}/gateway-tls" \
      "${GATEWAY_HOSTNAME}" "${ADMIN_HOSTNAME}")"
    CERT_ARN="$(aws acm import-certificate --certificate "fileb://${VPN_DIR}/gateway-tls/gateway-server.crt" \
      --private-key "fileb://${VPN_DIR}/gateway-tls/gateway-server.key" \
      --certificate-chain "fileb://${VPN_DIR}/gateway-tls/gateway-ca.crt" \
      --tags Key=ClaudeGatewayDeploymentId,Value="${DEPLOYMENT_ID}" --query CertificateArn --output text)"
    save_value CERT_ARN "${CERT_ARN}"
  fi
  save_value PRIVATE_CERT_SHA256 "${PRIVATE_CERT_SHA256}"
  deployment_state_record_resource "${STATE_FILE}" tls AWS::CertificateManager::Certificate "${CERT_ARN}" \
    created_outside_gateway_stack deployer acm_delete_certificate active
fi

context=(
  -c "deploymentId=${DEPLOYMENT_ID}" -c "deploymentMode=${DEPLOYMENT_MODE}" -c "region=${AWS_REGION}"
  -c "gatewayName=${GATEWAY_NAME}" -c "networkMode=${VPC_MODE}" -c "vpcMode=${VPC_MODE}"
  -c "subnetMode=${SUBNET_MODE}" -c "egressMode=${EGRESS_MODE}" -c "vpcCidr=${VPC_CIDR}"
  -c "azCount=${AZ_COUNT}" -c "natMode=${NAT_MODE:-single}" -c "vpnMode=${VPN_MODE}"
  -c "vpnAssociationMode=${VPN_ASSOCIATION_MODE:-single}" -c "vpnClientCidr=${VPN_CLIENT_CIDR:-10.73.0.0/22}"
  -c "endpointMode=${ENDPOINT_MODE}" -c "endpointPlacement=${ENDPOINT_PLACEMENT:-single}"
  -c "dnsMode=${DNS_MODE}" -c "zoneName=${PRIVATE_ZONE_NAME}" -c "certificateMode=${TLS_MODE}"
  -c "gatewayHostname=${GATEWAY_HOSTNAME}" -c "adminHostname=${ADMIN_HOSTNAME}"
  -c "gatewayTaskCount=${GATEWAY_TASK_COUNT}" -c "adminTaskCount=${ADMIN_TASK_COUNT}"
  -c "rdsMultiAz=${RDS_MULTI_AZ}" -c "retainData=${RETAIN_DATA}" -c "enabledModelIds=${ENABLED_MODEL_IDS}"
  -c 'adminRole=ClaudeGateway.Admin' -c "claudeVersion=${CLAUDE_VERSION}"
)
if [[ "${VPC_MODE}" == import ]]; then context+=(
  -c "vpcId=${VPC_ID}" -c "availabilityZones=${AVAILABILITY_ZONES}"
); fi
if [[ "${SUBNET_MODE}" == import ]]; then context+=(
  -c "publicSubnetIds=${PUBLIC_SUBNET_IDS}" -c "publicSubnetRouteTableIds=${PUBLIC_SUBNET_ROUTE_TABLE_IDS}"
  -c "appSubnetIds=${APP_SUBNET_IDS}" -c "appSubnetRouteTableIds=${APP_SUBNET_ROUTE_TABLE_IDS}"
  -c "dbSubnetIds=${DB_SUBNET_IDS}" -c "dbSubnetRouteTableIds=${DB_SUBNET_ROUTE_TABLE_IDS}"
); fi
[[ -z "${INTERNET_GATEWAY_ID:-}" ]] || context+=( -c "internetGatewayId=${INTERNET_GATEWAY_ID}" )
[[ -z "${IMPORTED_EGRESS_TARGETS:-}" ]] || context+=( -c "importedEgressTargets=${IMPORTED_EGRESS_TARGETS}" )
[[ -z "${CREATED_SUBNET_CIDRS:-}" ]] || context+=( -c "createdSubnetCidrs=${CREATED_SUBNET_CIDRS}" )
if [[ "${VPN_MODE}" == create ]]; then context+=( -c "vpnServerCertificateArn=${VPN_SERVER_CERTIFICATE_ARN}" \
  -c "vpnClientCertificateArn=${VPN_CLIENT_CERTIFICATE_ARN}" ); else context+=( -c "importedVpnEndpointId=${CLIENT_VPN_ENDPOINT_ID}" \
  -c "ingressSecurityGroupId=${CLIENT_VPN_SECURITY_GROUP_ID}" ); [[ -z "${INGRESS_CIDR:-}" ]] || context+=( -c "ingressCidr=${INGRESS_CIDR}" ); fi
[[ "${ENDPOINT_MODE}" != import ]] || context+=( -c "importedEndpointIds=${IMPORTED_ENDPOINT_IDS}" )
[[ -z "${ENDPOINT_CLIENT_SECURITY_GROUP_ID:-}" ]] || context+=( \
  -c "endpointClientSecurityGroupId=${ENDPOINT_CLIENT_SECURITY_GROUP_ID}" )
[[ "${DNS_MODE}" != import ]] || context+=( -c "zoneId=${HOSTED_ZONE_ID}" )
if [[ "${TLS_MODE}" == request-public ]]; then context+=( -c "publicZoneId=${PUBLIC_HOSTED_ZONE_ID}" \
  -c "publicZoneName=${PUBLIC_HOSTED_ZONE_NAME}" ); else context+=( -c "certArn=${CERT_ARN}" ); fi

record_stack_resources() {
  local stack_name="$1" _logical_id resource_type physical_id status
  deployment_state_record_stack "${STATE_FILE}" "${stack_name}" created_by_deployment active
  while IFS=$'\t' read -r _logical_id resource_type physical_id status; do
    [[ -n "${physical_id}" && "${physical_id}" != None ]] || continue
    deployment_state_record_resource "${STATE_FILE}" "${stack_name}" "${resource_type}" "${physical_id}" \
      created_by_deployment "cloudformation:${stack_name}" "cloudformation_delete_stack:${stack_name}" "${status}" "${stack_name}"
  done < <(aws cloudformation list-stack-resources --stack-name "${stack_name}" \
    --query 'StackResourceSummaries[].[LogicalResourceId,ResourceType,PhysicalResourceId,ResourceStatus]' --output text)
}

cd "${CDK_DIR}"; npm ci
CURRENT_PHASE='cdk-bootstrap'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
CDK_BOOTSTRAP_EXISTED=false; aws cloudformation describe-stacks --stack-name CDKToolkit >/dev/null 2>&1 && CDK_BOOTSTRAP_EXISTED=true
npx cdk bootstrap "aws://${ACCOUNT_ID}/${AWS_REGION}"
if [[ "${CDK_BOOTSTRAP_EXISTED}" == false ]]; then
  deployment_state_record_bootstrap "${STATE_FILE}" true
  deployment_state_record_resource "${STATE_FILE}" bootstrap AWS::CloudFormation::Stack CDKToolkit \
    created_outside_gateway_stack cdk_bootstrap retain_unless_explicit active CDKToolkit
else deployment_state_record_bootstrap "${STATE_FILE}" false; fi

CURRENT_PHASE='network-stack'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
deployment_state_record_stack "${STATE_FILE}" "${NETWORK_STACK}" created_by_deployment planned
npx cdk deploy "${NETWORK_STACK}" --require-approval never "${context[@]}"
record_stack_resources "${NETWORK_STACK}"
if [[ "${VPC_MODE}" == create || "${SUBNET_MODE}" == create ]]; then
  for output in VpcId VpcCidr AvailabilityZones PublicSubnetIds AppSubnetIds DbSubnetIds \
      PublicSubnetRouteTableIds AppSubnetRouteTableIds DbSubnetRouteTableIds; do
    value="$(aws cloudformation describe-stacks --stack-name "${NETWORK_STACK}" \
      --query "Stacks[0].Outputs[?OutputKey=='${output}'].OutputValue" --output text)"
    case "${output}" in VpcId) VPC_ID="${value}";; VpcCidr) VPC_CIDR="${value}";; AvailabilityZones) AVAILABILITY_ZONES="${value}";;
      PublicSubnetIds) PUBLIC_SUBNET_IDS="${value}";; AppSubnetIds) APP_SUBNET_IDS="${value}";; DbSubnetIds) DB_SUBNET_IDS="${value}";;
      PublicSubnetRouteTableIds) PUBLIC_SUBNET_ROUTE_TABLE_IDS="${value}";;
      AppSubnetRouteTableIds) APP_SUBNET_ROUTE_TABLE_IDS="${value}";;
      DbSubnetRouteTableIds) DB_SUBNET_ROUTE_TABLE_IDS="${value}";; esac
  done
  for variable in VPC_ID VPC_CIDR AVAILABILITY_ZONES PUBLIC_SUBNET_IDS APP_SUBNET_IDS DB_SUBNET_IDS \
      PUBLIC_SUBNET_ROUTE_TABLE_IDS APP_SUBNET_ROUTE_TABLE_IDS DB_SUBNET_ROUTE_TABLE_IDS; do
    save_value "${variable}" "${!variable}"
  done
fi
if [[ "${DNS_MODE}" == import && "${VPC_MODE}" == create ]]; then
  ZONE_JSON="$(aws route53 get-hosted-zone --id "${HOSTED_ZONE_ID}")"
  if [[ "$(printf '%s' "${ZONE_JSON}" | jq -r --arg vpc "${VPC_ID}" '[.VPCs[]?|select(.VPCId==$vpc)]|length')" -eq 0 ]]; then
    aws route53 associate-vpc-with-hosted-zone --hosted-zone-id "${HOSTED_ZONE_ID}" \
      --vpc "VPCRegion=${AWS_REGION},VPCId=${VPC_ID}" >/dev/null
    deployment_state_record_resource "${STATE_FILE}" dns_association Custom::Route53VPCAssociation \
      "${HOSTED_ZONE_ID}:${VPC_ID}" created_outside_gateway_stack deployer route53_disassociate_vpc active
  fi
fi

CURRENT_PHASE='image-repository-stack'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
if ! aws cloudformation describe-stacks --stack-name "${RUNTIME_STACK}" >/dev/null 2>&1; then
  deployment_state_record_stack "${STATE_FILE}" "${RUNTIME_STACK}" created_by_deployment planned
  npx cdk deploy --exclusively "${RUNTIME_STACK}" --require-approval never -c imageReady=false "${context[@]}"
  record_stack_resources "${RUNTIME_STACK}"
fi
GATEWAY_ECR_URI="$(aws cloudformation describe-stacks --stack-name "${RUNTIME_STACK}" \
  --query "Stacks[0].Outputs[?OutputKey=='GatewayEcrRepositoryUri'].OutputValue" --output text)"
ADMIN_ECR_URI="$(aws cloudformation describe-stacks --stack-name "${RUNTIME_STACK}" \
  --query "Stacks[0].Outputs[?OutputKey=='AdminEcrRepositoryUri'].OutputValue" --output text)"
[[ -n "${GATEWAY_ECR_URI}" && -n "${ADMIN_ECR_URI}" ]] || die 'ECR bootstrap outputs are missing.'

# IDENTITY_IMAGES_RUNTIME_FLOW
CURRENT_PHASE='entra-application'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
OIDC_ISSUER="https://login.microsoftonline.com/${ENTRA_TENANT_ID}/v2.0"; OIDC_CLIENT_SECRET=''; NEEDS_OIDC_SECRET=false
USER_ROLE_VALUE='ClaudeGateway.User'; ADMIN_ROLE_VALUE='ClaudeGateway.Admin'; ENTRA_SECRET_VALIDITY_DAYS="${ENTRA_SECRET_VALIDITY_DAYS:-180}"
entra_password_expiry() {
  if date -u "-v+${ENTRA_SECRET_VALIDITY_DAYS}d" '+%Y-%m-%dT%H:%M:%SZ' >/dev/null 2>&1; then
    date -u "-v+${ENTRA_SECRET_VALIDITY_DAYS}d" '+%Y-%m-%dT%H:%M:%SZ'
  else date -u -d "+${ENTRA_SECRET_VALIDITY_DAYS} days" '+%Y-%m-%dT%H:%M:%SZ'; fi
}
create_entra_secret() {
  local response
  response="$(az rest --method POST --uri "https://graph.microsoft.com/v1.0/applications/${ENTRA_APP_OBJECT_ID}/addPassword" \
    --body "$(jq -n --arg expiry "$(entra_password_expiry)" \
      '{passwordCredential:{displayName:"Claude Gateway deployment",endDateTime:$expiry}}')")"
  OIDC_CLIENT_SECRET="$(printf '%s' "${response}" | jq -r '.secretText//empty')"
  [[ -n "${OIDC_CLIENT_SECRET}" ]] || die 'Microsoft Graph did not return an OIDC secret.'
}
if [[ -z "${OIDC_CLIENT_ID:-}" ]]; then
  USER_ROLE_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"; ADMIN_ROLE_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  ENTRA_APP_NAME="${ENTRA_APP_NAME:-Claude Apps Gateway}"
  APP_RESPONSE="$(az rest --method POST --uri 'https://graph.microsoft.com/v1.0/applications' --body "$(jq -n \
    --arg name "${ENTRA_APP_NAME}" --arg redirect "https://${GATEWAY_HOSTNAME}/oauth/callback" \
    --arg deployment "${DEPLOYMENT_ID}" --arg user_id "${USER_ROLE_ID}" --arg admin_id "${ADMIN_ROLE_ID}" \
    '{displayName:$name,signInAudience:"AzureADMyOrg",tags:["ClaudeAppsGateway",("DeploymentId:"+$deployment)],
      web:{redirectUris:[$redirect]},optionalClaims:{idToken:[{name:"email",essential:false}],accessToken:[],saml2Token:[]},appRoles:[
      {allowedMemberTypes:["User"],description:"Use Claude Apps Gateway",displayName:"Gateway user",id:$user_id,isEnabled:true,value:"ClaudeGateway.User"},
      {allowedMemberTypes:["User"],description:"Administer Claude Apps Gateway",displayName:"Gateway administrator",id:$admin_id,isEnabled:true,value:"ClaudeGateway.Admin"}]}')")"
  OIDC_CLIENT_ID="$(printf '%s' "${APP_RESPONSE}" | jq -r .appId)"; ENTRA_APP_OBJECT_ID="$(printf '%s' "${APP_RESPONSE}" | jq -r .id)"
  ENTRA_APP_MANAGED=true
  for variable in OIDC_CLIENT_ID ENTRA_APP_OBJECT_ID ENTRA_APP_MANAGED; do save_value "${variable}" "${!variable}"; done
  deployment_state_record_entra "${STATE_FILE}" "${ENTRA_TENANT_ID}" "${OIDC_CLIENT_ID}" "${ENTRA_APP_OBJECT_ID}" '' true
  for _attempt in 1 2 3 4 5 6; do
    SP_RESPONSE="$(az rest --method POST --uri 'https://graph.microsoft.com/v1.0/servicePrincipals' \
      --body "$(jq -n --arg app "${OIDC_CLIENT_ID}" '{appId:$app}')" 2>/dev/null || true)"
    ENTRA_SERVICE_PRINCIPAL_ID="$(printf '%s' "${SP_RESPONSE}" | jq -r '.id//empty')"; [[ -z "${ENTRA_SERVICE_PRINCIPAL_ID}" ]] || break; sleep 5
  done
  [[ -n "${ENTRA_SERVICE_PRINCIPAL_ID:-}" ]] || die 'Entra service-principal creation did not converge.'
  save_value ENTRA_SERVICE_PRINCIPAL_ID "${ENTRA_SERVICE_PRINCIPAL_ID}"; save_value OIDC_SECRET_CONFIGURED false
  NEEDS_OIDC_SECRET=true
  deployment_state_record_resource "${STATE_FILE}" entra Microsoft.Graph/application "${OIDC_CLIENT_ID}" \
    created_outside_gateway_stack deployer entra_delete_application active
else
  APP_RESPONSE="$(az ad app show --id "${OIDC_CLIENT_ID}" --output json)"; SP_RESPONSE="$(az ad sp show --id "${OIDC_CLIENT_ID}" --output json)"
  ENTRA_APP_OBJECT_ID="${ENTRA_APP_OBJECT_ID:-$(printf '%s' "${APP_RESPONSE}" | jq -r .id)}"
  ENTRA_SERVICE_PRINCIPAL_ID="${ENTRA_SERVICE_PRINCIPAL_ID:-$(printf '%s' "${SP_RESPONSE}" | jq -r .id)}"
  USER_ROLE_ID="$(printf '%s' "${APP_RESPONSE}" | jq -r --arg value "${USER_ROLE_VALUE}" '.appRoles[]|select(.value==$value)|.id')"
  ADMIN_ROLE_ID="$(printf '%s' "${APP_RESPONSE}" | jq -r --arg value "${ADMIN_ROLE_VALUE}" '.appRoles[]|select(.value==$value)|.id')"
  [[ -n "${USER_ROLE_ID}" && -n "${ADMIN_ROLE_ID}" ]] || die 'Existing Entra app needs Gateway user/admin roles.'
  ENTRA_APP_MANAGED="${ENTRA_APP_MANAGED:-false}"; origin=imported_reused; cleanup=retain; owner=operator
  if [[ "${ENTRA_APP_MANAGED}" == true ]]; then origin=created_outside_gateway_stack; cleanup=entra_delete_application; owner=deployer; fi
  deployment_state_record_resource "${STATE_FILE}" entra Microsoft.Graph/application "${OIDC_CLIENT_ID}" "${origin}" "${owner}" "${cleanup}" active
  [[ "${ROTATE_OIDC_SECRET:-false}" != true && "${OIDC_SECRET_CONFIGURED:-false}" == true ]] || NEEDS_OIDC_SECRET=true
fi
EXPECTED_OIDC_REDIRECT="https://${GATEWAY_HOSTNAME}/oauth/callback"
if [[ "${ENTRA_APP_MANAGED}" == true ]]; then
  REDIRECT_URIS="$(printf '%s' "${APP_RESPONSE}" | jq --arg redirect "${EXPECTED_OIDC_REDIRECT}" \
    '((.web.redirectUris // []) + [$redirect] | unique)')"
  az rest --method PATCH --uri "https://graph.microsoft.com/v1.0/applications/${ENTRA_APP_OBJECT_ID}" \
    --body "$(jq -n --argjson redirects "${REDIRECT_URIS}" \
      '{web:{redirectUris:$redirects},optionalClaims:{idToken:[{name:"email",essential:false}],accessToken:[],saml2Token:[]}}')" >/dev/null
  az rest --method PATCH --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}" \
    --body '{"appRoleAssignmentRequired":true}' >/dev/null
else
  printf '%s' "${APP_RESPONSE}" | jq -e --arg redirect "${EXPECTED_OIDC_REDIRECT}" \
    'any(.web.redirectUris[]?; . == $redirect)' >/dev/null \
    || die "Imported Entra app must already contain redirect URI ${EXPECTED_OIDC_REDIRECT}; it was retained without modification."
  [[ "$(printf '%s' "${SP_RESPONSE}" | jq -r '.appRoleAssignmentRequired')" == true ]] \
    || die 'Imported Entra service principal must already require app-role assignment; it was retained without modification.'
fi
deployment_state_record_entra "${STATE_FILE}" "${ENTRA_TENANT_ID}" "${OIDC_CLIENT_ID}" "${ENTRA_APP_OBJECT_ID}" \
  "${ENTRA_SERVICE_PRINCIPAL_ID}" "$([[ "${ENTRA_APP_MANAGED}" == true ]] && printf true || printf false)"
ensure_role_assignment() {
  local group_id="$1" role_id="$2" assignments assignment_response assignment_id
  [[ -n "${group_id}" ]] || return
  assignments="$(az rest --method GET --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}/appRoleAssignedTo?\$select=principalId,appRoleId")"
  if ! printf '%s' "${assignments}" | jq -e --arg p "${group_id}" --arg r "${role_id}" \
      '.value[]|select(.principalId==$p and .appRoleId==$r)' >/dev/null; then
    assignment_response="$(az rest --method POST \
      --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${ENTRA_SERVICE_PRINCIPAL_ID}/appRoleAssignedTo" \
      --body "$(jq -n --arg p "${group_id}" --arg s "${ENTRA_SERVICE_PRINCIPAL_ID}" --arg r "${role_id}" \
        '{principalId:$p,resourceId:$s,appRoleId:$r}')")"
    assignment_id="$(printf '%s' "${assignment_response}" | jq -r '.id')"
    deployment_state_record_resource "${STATE_FILE}" entra_assignment Microsoft.Graph/appRoleAssignment \
      "${assignment_id}" created_outside_gateway_stack deployer \
      "entra_delete_app_role_assignment:${ENTRA_SERVICE_PRINCIPAL_ID}" active
  fi
}
ensure_role_assignment "${ENTRA_USER_GROUP_ID:-}" "${USER_ROLE_ID}"; ensure_role_assignment "${ENTRA_ADMIN_GROUP_ID:-}" "${ADMIN_ROLE_ID}"
[[ -n "${ENTRA_USER_GROUP_ID:-}${ENTRA_ADMIN_GROUP_ID:-}" ]] || warn 'No Entra group is assigned; assignment is required before sign-in.'
if [[ "${NEEDS_OIDC_SECRET}" == true ]]; then
  if [[ "${ENTRA_APP_MANAGED}" == true ]]; then create_entra_secret
  elif [[ -n "${OIDC_CLIENT_SECRET_INPUT:-}" ]]; then OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET_INPUT}"
  elif [[ "${NON_INTERACTIVE:-false}" == true ]]; then die 'Set OIDC_CLIENT_SECRET_INPUT for an imported app; it is never saved.'
  else read -r -s -p 'Existing Entra app client secret (not saved): ' OIDC_CLIENT_SECRET; printf '\n'; fi
fi

PUBLIC_URL="https://${GATEWAY_HOSTNAME}" AWS_REGION="${AWS_REGION}" OIDC_ISSUER="${OIDC_ISSUER}" \
OIDC_CLIENT_ID="${OIDC_CLIENT_ID}" ALLOWED_EMAIL_DOMAINS="${ALLOWED_EMAIL_DOMAINS}" \
TEMPLATE="${CDK_DIR}/gateway.yaml.template" OUT="${CDK_DIR}/gateway.yaml" "${CDK_DIR}/scripts/stamp-config.sh"
sha256_file() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"|awk '{print $1}'; else sha256sum "$1"|awk '{print $1}'; fi; }
hash_lines() { if command -v shasum >/dev/null 2>&1; then shasum -a 256|awk '{print substr($1,1,12)}'; else sha256sum|awk '{print substr($1,1,12)}'; fi; }
CURRENT_PHASE='verified-gateway-binary'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
RELEASES_URL='https://downloads.claude.ai/claude-code-releases'; KEYS_URL='https://downloads.claude.ai/keys/claude-code.asc'
GPG_FINGERPRINT='31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'; TEMPORARY_RELEASE="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-release.XXXXXX")"
curl -fsSL "${KEYS_URL}"|gpg --import >/dev/null 2>&1
gpg --fingerprint security@anthropic.com 2>/dev/null|tr -d ' '|grep -qi "${GPG_FINGERPRINT}" || die 'Signing-key fingerprint mismatch.'
curl -fsSL -o "${TEMPORARY_RELEASE}/manifest.json" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json"
curl -fsSL -o "${TEMPORARY_RELEASE}/manifest.json.sig" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json.sig"
gpg --verify "${TEMPORARY_RELEASE}/manifest.json.sig" "${TEMPORARY_RELEASE}/manifest.json" >/dev/null 2>&1 || die 'Manifest signature failed.'
EXPECTED_SHA="$(jq -r '.platforms["linux-x64"].checksum' "${TEMPORARY_RELEASE}/manifest.json")"
if [[ ! -f "${CDK_DIR}/claude" || "$(sha256_file "${CDK_DIR}/claude" 2>/dev/null || true)" != "${EXPECTED_SHA}" ]]; then
  curl -fL -o "${CDK_DIR}/claude" "${RELEASES_URL}/${CLAUDE_VERSION}/linux-x64/claude"; fi
[[ "$(sha256_file "${CDK_DIR}/claude")" == "${EXPECTED_SHA}" ]] || die 'Claude binary checksum mismatch.'
GATEWAY_IMAGE_HASH="$(for relative in Dockerfile gateway.yaml configure-and-run.go claude; do printf '%s %s\n' "${relative}" "$(sha256_file "${CDK_DIR}/${relative}")"; done|hash_lines)"
GATEWAY_IMAGE_TAG="${CLAUDE_VERSION}-${GATEWAY_IMAGE_HASH}"
ADMIN_IMAGE_HASH="$({ printf '%s\n' Dockerfile requirements.txt; cd "${ROOT_DIR}/admin-console" && find app -type f -print|sort; } | \
  while IFS= read -r relative; do printf '%s %s\n' "${relative}" "$(sha256_file "${ROOT_DIR}/admin-console/${relative}")"; done|hash_lines)"
ADMIN_IMAGE_TAG="admin-${ADMIN_IMAGE_HASH}"; GATEWAY_REPOSITORY_NAME="${GATEWAY_ECR_URI#*/}"; ADMIN_REPOSITORY_NAME="${ADMIN_ECR_URI#*/}"
GATEWAY_IMAGE_EXISTS=false; ADMIN_IMAGE_EXISTS=false
aws ecr describe-images --repository-name "${GATEWAY_REPOSITORY_NAME}" --image-ids "imageTag=${GATEWAY_IMAGE_TAG}" >/dev/null 2>&1 && GATEWAY_IMAGE_EXISTS=true
aws ecr describe-images --repository-name "${ADMIN_REPOSITORY_NAME}" --image-ids "imageTag=${ADMIN_IMAGE_TAG}" >/dev/null 2>&1 && ADMIN_IMAGE_EXISTS=true
if [[ "${GATEWAY_IMAGE_EXISTS}" != true || "${ADMIN_IMAGE_EXISTS}" != true ]]; then
  aws ecr get-login-password|docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"; fi
if [[ "${GATEWAY_IMAGE_EXISTS}" != true ]]; then docker build --platform=linux/amd64 --provenance=false \
  -t "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}" "${CDK_DIR}"; docker push "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}"; fi
if [[ "${ADMIN_IMAGE_EXISTS}" != true ]]; then docker build --platform=linux/amd64 --provenance=false \
  -t "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}" "${ROOT_DIR}/admin-console"; docker push "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}"; fi
deployment_state_record_images "${STATE_FILE}" "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}" "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}"

CURRENT_PHASE='access-and-runtime-stacks'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"
deployment_state_record_stack "${STATE_FILE}" "${ACCESS_STACK}" created_by_deployment planned
deployment_state_record_stack "${STATE_FILE}" "${RUNTIME_STACK}" created_by_deployment planned
npx cdk deploy "${ACCESS_STACK}" "${RUNTIME_STACK}" --require-approval never -c imageReady=true \
  -c "imageTag=${GATEWAY_IMAGE_TAG}" -c "adminImageTag=${ADMIN_IMAGE_TAG}" "${context[@]}"
record_stack_resources "${ACCESS_STACK}"; record_stack_resources "${RUNTIME_STACK}"
HOSTED_ZONE_ID="$(aws cloudformation describe-stacks --stack-name "${ACCESS_STACK}" --query "Stacks[0].Outputs[?OutputKey=='PrivateHostedZoneId'].OutputValue" --output text)"
CERT_ARN="$(aws cloudformation describe-stacks --stack-name "${ACCESS_STACK}" --query "Stacks[0].Outputs[?OutputKey=='GatewayCertificateArn'].OutputValue" --output text)"
save_value HOSTED_ZONE_ID "${HOSTED_ZONE_ID}"; save_value CERT_ARN "${CERT_ARN}"
OIDC_SECRET_NAME="$(aws cloudformation describe-stacks --stack-name "${RUNTIME_STACK}" --query "Stacks[0].Outputs[?OutputKey=='OidcSecretName'].OutputValue" --output text)"
BASELINE_TASK_DEFINITION="$(aws cloudformation describe-stacks --stack-name "${RUNTIME_STACK}" --query "Stacks[0].Outputs[?OutputKey=='GatewayTaskDefinitionArn'].OutputValue" --output text)"
if [[ -n "${OIDC_CLIENT_SECRET}" ]]; then
  printf '%s' "${OIDC_CLIENT_SECRET}"|aws secretsmanager put-secret-value --secret-id "${OIDC_SECRET_NAME}" --secret-string file:///dev/stdin >/dev/null
  aws secretsmanager tag-resource --secret-id "${OIDC_SECRET_NAME}" --tags Key=ClaudeGatewayConfigured,Value=true
  save_value OIDC_SECRET_CONFIGURED true; save_value ROTATE_OIDC_SECRET false
else
  configured="$(aws secretsmanager describe-secret --secret-id "${OIDC_SECRET_NAME}" --query "Tags[?Key=='ClaudeGatewayConfigured'].Value|[0]" --output text)"
  [[ "${configured}" == true ]] || die 'No confirmed Entra secret exists; request rotation and rerun.'
fi
unset OIDC_CLIENT_SECRET OIDC_CLIENT_SECRET_INPUT || true
aws ecs update-service --cluster "${GATEWAY_NAME}" --service "${GATEWAY_NAME}" --task-definition "${BASELINE_TASK_DEFINITION}" --force-new-deployment >/dev/null
if [[ "${VPN_MODE}" == create ]]; then
  CLIENT_VPN_ENDPOINT_ID="$(aws cloudformation describe-stacks --stack-name "${ACCESS_STACK}" --query "Stacks[0].Outputs[?OutputKey=='ClientVpnEndpointId'].OutputValue" --output text)"
  CLIENT_VPN_SECURITY_GROUP_ID="$(aws cloudformation describe-stacks --stack-name "${ACCESS_STACK}" --query "Stacks[0].Outputs[?OutputKey=='ClientVpnSecurityGroupId'].OutputValue" --output text)"
  save_value CLIENT_VPN_ENDPOINT_ID "${CLIENT_VPN_ENDPOINT_ID}"; save_value CLIENT_VPN_SECURITY_GROUP_ID "${CLIENT_VPN_SECURITY_GROUP_ID}"
  aws ec2 export-client-vpn-client-configuration --client-vpn-endpoint-id "${CLIENT_VPN_ENDPOINT_ID}" --query ClientConfiguration --output text > "${VPN_DIR}/base.ovpn"
  "${ROOT_DIR}/scripts/assemble-vpn-profile.sh" "${VPN_DIR}/base.ovpn" "${VPN_DIR}/vpn-client.crt" "${VPN_DIR}/vpn-client.key" "${VPN_DIR}/${GATEWAY_NAME}.ovpn"
  VPN_PROFILE_SECRET_NAME="${GATEWAY_NAME}/${DEPLOYMENT_ID}/vpn-profile"
  if aws secretsmanager describe-secret --secret-id "${VPN_PROFILE_SECRET_NAME}" >/dev/null 2>&1; then
    VPN_PROFILE_SECRET_ARN="$(aws secretsmanager describe-secret --secret-id "${VPN_PROFILE_SECRET_NAME}" \
      --query ARN --output text)"
    VPN_PROFILE_SECRET_OWNER="$(aws secretsmanager describe-secret --secret-id "${VPN_PROFILE_SECRET_NAME}" \
      --query "Tags[?Key=='ClaudeGatewayDeploymentId'].Value|[0]" --output text)"
    [[ "${VPN_PROFILE_SECRET_OWNER}" == "${DEPLOYMENT_ID}" ]] \
      || die "Existing VPN profile secret ${VPN_PROFILE_SECRET_NAME} is not owned by this deployment."
    aws secretsmanager put-secret-value --secret-id "${VPN_PROFILE_SECRET_NAME}" --secret-string "file://${VPN_DIR}/${GATEWAY_NAME}.ovpn" >/dev/null
  else
    VPN_PROFILE_SECRET_ARN="$(aws secretsmanager create-secret --name "${VPN_PROFILE_SECRET_NAME}" \
      --description 'Ready-to-import mutual-TLS Client VPN profile' --secret-string "file://${VPN_DIR}/${GATEWAY_NAME}.ovpn" \
      --tags Key=ClaudeGatewayDeploymentId,Value="${DEPLOYMENT_ID}" --query ARN --output text)"
  fi
  deployment_state_record_resource "${STATE_FILE}" vpn_profile AWS::SecretsManager::Secret "${VPN_PROFILE_SECRET_ARN}" \
    created_outside_gateway_stack deployer secretsmanager_delete_secret active
fi
[[ -z "${TEMPORARY_RELEASE}" || "$(basename "${TEMPORARY_RELEASE}")" != claude-gateway-release.* ]] || rm -rf "${TEMPORARY_RELEASE}"
TEMPORARY_RELEASE=''; CURRENT_PHASE='complete'; deployment_state_phase "${STATE_FILE}" "${CURRENT_PHASE}"; DEPLOYMENT_COMPLETE=true
printf '\nDeployment completed.\n  Gateway:       https://%s\n  Admin console: https://%s\n' "${GATEWAY_HOSTNAME}" "${ADMIN_HOSTNAME}"
[[ "${VPN_MODE}" != create ]] || printf '  VPN profile:   %s/%s.ovpn\n' "${VPN_DIR}" "${GATEWAY_NAME}"
if [[ "${TLS_MODE}" == private ]]; then printf '\nConfirm this SHA-256 fingerprint on first Claude login:\n  %s\n' "${PRIVATE_CERT_SHA256}"; \
  printf 'The admin browser warns until the separate gateway CA is trusted; this is unrelated to VPN trust.\n'; fi
printf '  Cleanup:       ./destroy.sh --all-created\n'

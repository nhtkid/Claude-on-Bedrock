#!/usr/bin/env bash
# Interactive, repeatable deployment for an existing private AWS network.
# Secrets remain in process memory and are written directly to Secrets Manager.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${ROOT_DIR}/.env}"
CDK_DIR="${ROOT_DIR}/cdk"

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [[ ! -f "${CONFIG_FILE}" ]]; then
  cp "${ROOT_DIR}/.env.example" "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"
  info "Created ${CONFIG_FILE}; the wizard will fill non-secret values."
fi

# shellcheck disable=SC1090
source "${CONFIG_FILE}"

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
  local variable="$1" label="$2" default_value="${3:-}" current answer
  current="${!variable:-}"
  if [[ -n "${current}" ]]; then return; fi
  if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then
    die "${variable} is required in ${CONFIG_FILE}"
  fi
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
  local variable="$1" label="$2" current answer
  current="${!variable:-}"
  if [[ -n "${current}" || "${NON_INTERACTIVE:-false}" == "true" ]]; then return; fi
  read -r -p "${label} (leave blank to skip): " answer
  if [[ -n "${answer}" ]]; then
    printf -v "${variable}" '%s' "${answer}"
    export "${variable}"
    save_value "${variable}" "${answer}"
  fi
}

confirm() {
  if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then return; fi
  local answer
  read -r -p "$1 [y/N]: " answer
  [[ "${answer}" =~ ^[Yy]$ ]] || die "Deployment cancelled."
}

for command_name in aws az curl docker gpg jq node npm npx openssl uuidgen; do
  command -v "${command_name}" >/dev/null 2>&1 || die "Required command not found: ${command_name}"
done
NODE_MAJOR="$(node -p 'Number(process.versions.node.split(".")[0])')"
[[ "${NODE_MAJOR}" -ge 20 ]] || die "Node.js 20 or later is required by the current AWS CDK."

prompt_optional AWS_PROFILE "AWS CLI profile for deployment"
prompt_required AWS_REGION "AWS deployment region" "ap-southeast-2"
prompt_required GATEWAY_NAME "Resource name prefix" "claude-gateway"
prompt_required ENTRA_TENANT_ID "Microsoft Entra tenant ID"
prompt_required ENTRA_APP_NAME "Entra application name" "Claude Apps Gateway"
prompt_required GATEWAY_HOSTNAME "Private gateway hostname"
prompt_required ADMIN_HOSTNAME "Private admin-console hostname"
prompt_required HOSTED_ZONE_ID "Route 53 private hosted-zone ID"
prompt_required HOSTED_ZONE_NAME "Route 53 private hosted-zone name"
prompt_required CERT_ARN "ACM certificate ARN covering both hostnames"
prompt_required ALLOWED_EMAIL_DOMAINS "Allowed email domains (comma-separated)"
prompt_required VPC_ID "Existing VPC ID"
prompt_required VPC_CIDR "Existing VPC CIDR"
prompt_required AVAILABILITY_ZONES "Two Availability Zones (comma-separated)"
prompt_required APP_SUBNET_IDS "Two private application subnet IDs (comma-separated)"
prompt_required DB_SUBNET_IDS "Two isolated database subnet IDs (comma-separated)"
if [[ "${CREATE_VPC_ENDPOINTS:-true}" == "true" ]]; then
  prompt_required APP_SUBNET_ROUTE_TABLE_IDS "Application route-table IDs (one or two, comma-separated)"
fi
prompt_optional CLIENT_VPN_SECURITY_GROUP_ID "Security group attached to AWS Client VPN associations (preferred)"
if [[ -z "${CLIENT_VPN_SECURITY_GROUP_ID:-}" ]]; then
  prompt_required INGRESS_CIDR "Private network ingress CIDR"
fi
prompt_optional ENTRA_USER_GROUP_ID "Entra group object ID for gateway users"
prompt_optional ENTRA_ADMIN_GROUP_ID "Entra group object ID for gateway administrators"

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

if ! aws sts get-caller-identity >/dev/null 2>&1; then
  if [[ -n "${AWS_PROFILE:-}" ]]; then
    info "AWS session is missing or expired; starting IAM Identity Center login."
    aws sso login --profile "${AWS_PROFILE}"
  else
    die "AWS authentication is required. Configure AWS CLI credentials or set AWS_PROFILE and rerun."
  fi
fi
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"

AZ_TENANT="$(az account show --query tenantId --output tsv 2>/dev/null || true)"
if [[ "${AZ_TENANT}" != "${ENTRA_TENANT_ID}" ]]; then
  info "Starting Microsoft Entra device-code login for tenant ${ENTRA_TENANT_ID}."
  az login --tenant "${ENTRA_TENANT_ID}" --allow-no-subscriptions --use-device-code >/dev/null
fi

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

APP_EFFECTIVE_ROUTE_TABLES=()
for subnet_id in "${APP_SUBNET_ARRAY[@]}"; do
  effective_id="$(effective_route_table "${subnet_id}")"
  APP_EFFECTIVE_ROUTE_TABLES+=( "${effective_id}" )
  default_routes="$(aws ec2 describe-route-tables --route-table-ids "${effective_id}" \
    --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'])" --output text)"
  if [[ "${default_routes}" -eq 0 ]]; then
    warn "Application subnet ${subnet_id} has no active IPv4 default route; confirm Entra HTTPS egress through an explicit proxy."
  fi
done
for subnet_id in "${DB_SUBNET_ARRAY[@]}"; do
  effective_id="$(effective_route_table "${subnet_id}")"
  default_routes="$(aws ec2 describe-route-tables --route-table-ids "${effective_id}" \
    --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'])" --output text)"
  [[ "${default_routes}" -eq 0 ]] \
    || die "Database subnet ${subnet_id} has an active IPv4 default route; isolated database subnets are required."
done

if [[ "${CREATE_VPC_ENDPOINTS}" == "true" ]]; then
  IFS=',' read -r -a ROUTE_TABLE_ARRAY <<< "${APP_SUBNET_ROUTE_TABLE_IDS}"
  [[ "${#ROUTE_TABLE_ARRAY[@]}" -ge 1 && "${#ROUTE_TABLE_ARRAY[@]}" -le 2 ]] \
    || die "One or two application route-table IDs are required."
  for route_table_id in "${ROUTE_TABLE_ARRAY[@]}"; do
    route_table_vpc="$(aws ec2 describe-route-tables --route-table-ids "${route_table_id}" \
      --query 'RouteTables[0].VpcId' --output text)"
    [[ "${route_table_vpc}" == "${VPC_ID}" ]] || die "Route table ${route_table_id} is not in VPC ${VPC_ID}."
  done
  for effective_id in "${APP_EFFECTIVE_ROUTE_TABLES[@]}"; do
    route_table_found=false
    for configured_id in "${ROUTE_TABLE_ARRAY[@]}"; do
      [[ "${effective_id}" == "${configured_id}" ]] && route_table_found=true
    done
    [[ "${route_table_found}" == "true" ]] \
      || die "APP_SUBNET_ROUTE_TABLE_IDS does not include effective application route table ${effective_id}."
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
  local hostname="$1" certificate_name prefix suffix
  while IFS= read -r certificate_name; do
    [[ "${certificate_name}" == "${hostname}" ]] && return 0
    if [[ "${certificate_name}" == \*.* ]]; then
      suffix="${certificate_name#*.}"
      if [[ "${hostname}" == *."${suffix}" ]]; then
        prefix="${hostname%.${suffix}}"
        [[ "${prefix}" != *.* ]] && return 0
      fi
    fi
  done < <(printf '%s' "${CERT_JSON}" | jq -r '.Certificate | [.DomainName, (.SubjectAlternativeNames // [])[]] | .[]')
  return 1
}
certificate_covers "${GATEWAY_HOSTNAME}" || die "ACM certificate does not cover ${GATEWAY_HOSTNAME}."
certificate_covers "${ADMIN_HOSTNAME}" || die "ACM certificate does not cover ${ADMIN_HOSTNAME}."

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

printf '\nDeployment summary\n'
printf '  AWS caller:       %s\n' "${CALLER_ARN}"
printf '  AWS account:      %s (%s)\n' "${ACCOUNT_ID}" "${AWS_REGION}"
printf '  Entra tenant:     %s\n' "${ENTRA_TENANT_ID}"
printf '  Existing VPC:     %s (%s)\n' "${VPC_ID}" "${VPC_CIDR}"
printf '  Gateway:          https://%s\n' "${GATEWAY_HOSTNAME}"
printf '  Admin console:    https://%s\n' "${ADMIN_HOSTNAME}"
printf '  Retain data:      %s\n\n' "${RETAIN_DATA}"
confirm "Create/update the Entra application and deploy this AWS environment?"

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
      --arg user_id "${USER_ROLE_ID}" \
      --arg admin_id "${ADMIN_ROLE_ID}" \
      --arg user_value "${USER_ROLE_VALUE}" \
      --arg admin_value "${ADMIN_ROLE_VALUE}" \
      '{displayName:$name,signInAudience:"AzureADMyOrg",web:{redirectUris:[$redirect]},
        optionalClaims:{idToken:[{name:"email",essential:false}],accessToken:[],saml2Token:[]},appRoles:[
        {allowedMemberTypes:["User"],description:"Use Claude Apps Gateway",displayName:"Gateway user",id:$user_id,isEnabled:true,value:$user_value},
        {allowedMemberTypes:["User"],description:"Administer Claude Apps Gateway",displayName:"Gateway administrator",id:$admin_id,isEnabled:true,value:$admin_value}
      ]}')")"
  OIDC_CLIENT_ID="$(printf '%s' "${app_response}" | jq -r '.appId')"
  ENTRA_APP_OBJECT_ID="$(printf '%s' "${app_response}" | jq -r '.id')"

  for attempt in 1 2 3 4 5 6; do
    sp_response="$(az rest --method POST --uri 'https://graph.microsoft.com/v1.0/servicePrincipals' \
      --body "$(jq -n --arg app_id "${OIDC_CLIENT_ID}" '{appId:$app_id}')" 2>/dev/null || true)"
    ENTRA_SERVICE_PRINCIPAL_ID="$(printf '%s' "${sp_response}" | jq -r '.id // empty')"
    [[ -n "${ENTRA_SERVICE_PRINCIPAL_ID}" ]] && break
    sleep 5
  done
  [[ -n "${ENTRA_SERVICE_PRINCIPAL_ID:-}" ]] || die "Entra service principal creation did not converge."
  NEEDS_OIDC_SECRET=true
  save_value OIDC_CLIENT_ID "${OIDC_CLIENT_ID}"
  save_value ENTRA_APP_OBJECT_ID "${ENTRA_APP_OBJECT_ID}"
  save_value ENTRA_SERVICE_PRINCIPAL_ID "${ENTRA_SERVICE_PRINCIPAL_ID}"
  save_value OIDC_SECRET_CONFIGURED false
else
  info "Using existing Entra application ${OIDC_CLIENT_ID}."
  app_response="$(az ad app show --id "${OIDC_CLIENT_ID}" --output json)"
  ENTRA_APP_OBJECT_ID="${ENTRA_APP_OBJECT_ID:-$(printf '%s' "${app_response}" | jq -r '.id')}"
  sp_response="$(az ad sp show --id "${OIDC_CLIENT_ID}" --output json)"
  ENTRA_SERVICE_PRINCIPAL_ID="${ENTRA_SERVICE_PRINCIPAL_ID:-$(printf '%s' "${sp_response}" | jq -r '.id')}"
  [[ -n "${ENTRA_APP_OBJECT_ID}" && "${ENTRA_APP_OBJECT_ID}" != "null" \
      && -n "${ENTRA_SERVICE_PRINCIPAL_ID}" && "${ENTRA_SERVICE_PRINCIPAL_ID}" != "null" ]] \
    || die "Could not resolve the existing Entra application and service principal object IDs."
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
npx cdk bootstrap "aws://${ACCOUNT_ID}/${AWS_REGION}"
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
temporary_release="$(mktemp -d)"
trap 'rm -rf "${temporary_release}"' EXIT INT TERM
curl -fsSL "${KEYS_URL}" | gpg --import >/dev/null 2>&1
gpg --fingerprint security@anthropic.com 2>/dev/null | tr -d ' ' | grep -qi "${GPG_FINGERPRINT}" \
  || die "Claude Code signing-key fingerprint did not match."
curl -fsSL -o "${temporary_release}/manifest.json" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json"
curl -fsSL -o "${temporary_release}/manifest.json.sig" "${RELEASES_URL}/${CLAUDE_VERSION}/manifest.json.sig"
gpg --verify "${temporary_release}/manifest.json.sig" "${temporary_release}/manifest.json" >/dev/null 2>&1 \
  || die "Claude Code manifest signature verification failed."
EXPECTED_SHA="$(jq -r '.platforms["linux-x64"].checksum' "${temporary_release}/manifest.json")"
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
  docker build --platform=linux/amd64 --provenance=false -t "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}" "${CDK_DIR}"
  docker push "${GATEWAY_ECR_URI}:${GATEWAY_IMAGE_TAG}"
else
  info "Gateway image ${GATEWAY_IMAGE_TAG} already exists; reusing it."
fi
if [[ "${ADMIN_IMAGE_EXISTS}" != "true" ]]; then
  docker build --platform=linux/amd64 --provenance=false -t "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}" "${ROOT_DIR}/admin-console"
  docker push "${ADMIN_ECR_URI}:${ADMIN_IMAGE_TAG}"
else
  info "Admin image ${ADMIN_IMAGE_TAG} already exists; reusing it."
fi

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

trap - EXIT INT TERM
rm -rf "${temporary_release}"
printf '\nDeployment submitted successfully.\n'
printf 'Gateway:       https://%s\n' "${GATEWAY_HOSTNAME}"
printf 'Admin console: https://%s\n' "${ADMIN_HOSTNAME}"
printf 'OIDC redirect: https://%s/oauth/callback\n' "${GATEWAY_HOSTNAME}"
printf 'Connect through the existing private network before running verification.\n'

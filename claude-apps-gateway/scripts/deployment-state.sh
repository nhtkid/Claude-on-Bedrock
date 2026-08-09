#!/usr/bin/env bash
# Shared, non-secret deployment journal helpers. This file is sourced by the
# deployer and cleanup scripts; it performs no work when executed directly.

deployment_timestamp() {
  date -u '+%Y-%m-%dT%H:%M:%SZ'
}

deployment_atomic_json() {
  local target="$1" content="$2" temporary
  temporary="$(mktemp "${target}.XXXXXX")"
  printf '%s\n' "${content}" > "${temporary}"
  chmod 600 "${temporary}"
  mv "${temporary}" "${target}"
}

deployment_state_merge() {
  local state_file="$1" patch_json="$2" current merged
  if [[ -f "${state_file}" ]]; then
    current="$(cat "${state_file}")"
  else
    current='{}'
  fi
  current="$(printf '%s' "${current}" | jq '
    if (.schema_version // 1) < 2 then
      .schema_version = 2
      | .resources = (.resources // [])
      | .cloudformation = ((.cloudformation // {}) + {
          stacks: ((.cloudformation.stacks // []) +
            (if .cloudformation.stack_name then [{name:.cloudformation.stack_name,origin:"created_by_deployment",status:"legacy_or_unknown"}] else [] end)
            | unique_by(.name))
        })
    else . end
  ')"
  merged="$(jq -n --argjson current "${current}" --argjson patch "${patch_json}" '$current * $patch')"
  deployment_atomic_json "${state_file}" "${merged}"
}

deployment_state_start() {
  local state_file="$1" stack_name="$2" config_file="$3" run_id deployment_id started existing_deployment_id
  run_id="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  existing_deployment_id=""
  if [[ -f "${state_file}" ]]; then
    existing_deployment_id="$(jq -r '.deployment.id // empty' "${state_file}" 2>/dev/null || true)"
  fi
  deployment_id="${existing_deployment_id:-$(uuidgen | tr '[:upper:]' '[:lower:]')}"
  started="$(deployment_timestamp)"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg run_id "${run_id}" --arg deployment_id "${deployment_id}" --arg started "${started}" \
    --arg stack_name "${stack_name}" --arg config_file "${config_file}" \
    '{schema_version:2,deployment:{id:$deployment_id},last_run:{id:$run_id,status:"running",phase:"workstation-precheck",started_at:$started,finished_at:null,error:null},cloudformation:{stack_name:$stack_name},local:{config_file:$config_file}}')"
}

deployment_state_phase() {
  local state_file="$1" phase="$2"
  deployment_state_merge "${state_file}" "$(jq -n --arg phase "${phase}" '{last_run:{phase:$phase}}')"
}

deployment_state_finish() {
  local state_file="$1" status="$2" error_message="${3:-}" finished
  finished="$(deployment_timestamp)"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg status "${status}" --arg error "${error_message}" --arg finished "${finished}" \
    '{last_run:{status:$status,finished_at:$finished,error:(if $error=="" then null else $error end)}}')"
}

deployment_state_record_aws() {
  local state_file="$1" account_id="$2" region="$3" caller_arn="$4" profile="$5"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg account_id "${account_id}" --arg region "${region}" \
    --arg caller_arn "${caller_arn}" --arg profile "${profile}" \
    '{aws:{account_id:$account_id,region:$region,caller_arn:$caller_arn,profile:$profile}}')"
}

deployment_state_record_prerequisites() {
  local state_file="$1" vpc_id="$2" zone_id="$3" certificate_arn="$4"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg vpc_id "${vpc_id}" --arg zone_id "${zone_id}" --arg certificate_arn "${certificate_arn}" \
    '{prerequisites:{vpc_id:$vpc_id,private_hosted_zone_id:$zone_id,certificate_arn:$certificate_arn}}')"
}

deployment_state_record_entra() {
  local state_file="$1" tenant_id="$2" client_id="$3" object_id="$4" service_principal_id="$5" managed="$6"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg tenant_id "${tenant_id}" --arg client_id "${client_id}" \
    --arg object_id "${object_id}" --arg service_principal_id "${service_principal_id}" \
    --argjson managed "${managed}" \
    '{entra:{tenant_id:$tenant_id,client_id:$client_id,object_id:$object_id,service_principal_id:$service_principal_id,managed_by_deployer:$managed}}')"
}

deployment_state_record_bootstrap() {
  local state_file="$1" managed="$2"
  deployment_state_merge "${state_file}" "$(jq -n --argjson managed "${managed}" '{cdk_bootstrap:{created_by_deployer:$managed}}')"
}

deployment_state_record_images() {
  local state_file="$1" gateway_image="$2" admin_image="$3"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg gateway "${gateway_image}" --arg admin "${admin_image}" \
    '{artifacts:{gateway_image:$gateway,admin_image:$admin}}')"
}

deployment_state_record_local_config() {
  local state_file="$1" created="$2"
  deployment_state_merge "${state_file}" "$(jq -n --argjson created "${created}" '{local:{config_created_by_deployer:$created}}')"
}

deployment_state_record_cleanup() {
  local state_file="$1" status="$2" details="$3" finished
  finished="$(deployment_timestamp)"
  deployment_state_merge "${state_file}" "$(jq -n \
    --arg status "${status}" --arg details "${details}" --arg finished "${finished}" \
    '{cleanup:{status:$status,finished_at:$finished,details:$details}}')"
}

deployment_state_record_stack() {
  local state_file="$1" stack_name="$2" origin="$3" status="$4" temporary
  temporary="$(mktemp "${state_file}.stack.XXXXXX")"
  jq --arg name "${stack_name}" --arg origin "${origin}" --arg status "${status}" '
    .schema_version = 2
    | .cloudformation.stacks = (((.cloudformation.stacks // []) | map(select(.name != $name)))
      + [{name:$name,origin:$origin,status:$status}])
  ' "${state_file}" > "${temporary}"
  chmod 600 "${temporary}"
  mv "${temporary}" "${state_file}"
}

deployment_state_record_resource() {
  local state_file="$1" family="$2" resource_type="$3" physical_id="$4" origin="$5"
  local owner="$6" cleanup_action="$7" status="${8:-recorded}" stack_name="${9:-}" temporary
  [[ -n "${physical_id}" && "${physical_id}" != "None" ]] || return 0
  case "${origin}" in
    created_by_deployment|imported_reused|created_outside_gateway_stack) ;;
    *) printf 'Invalid resource origin: %s\n' "${origin}" >&2; return 1 ;;
  esac
  temporary="$(mktemp "${state_file}.resource.XXXXXX")"
  jq --arg family "${family}" --arg type "${resource_type}" --arg id "${physical_id}" \
    --arg origin "${origin}" --arg owner "${owner}" --arg cleanup "${cleanup_action}" \
    --arg status "${status}" --arg stack "${stack_name}" '
    .schema_version = 2
    | .resources = (((.resources // []) | map(select(.physical_id != $id or .resource_type != $type))) + [{
        family:$family,resource_type:$type,physical_id:$id,origin:$origin,
        owner:$owner,stack_name:(if $stack == "" then null else $stack end),
        status:$status,cleanup_action:$cleanup,updated_at:(now | todateiso8601)
      }])
  ' "${state_file}" > "${temporary}"
  chmod 600 "${temporary}"
  mv "${temporary}" "${state_file}"
}

deployment_state_mark_resource() {
  local state_file="$1" resource_type="$2" physical_id="$3" status="$4" temporary
  temporary="$(mktemp "${state_file}.resource-status.XXXXXX")"
  jq --arg type "${resource_type}" --arg id "${physical_id}" --arg status "${status}" '
    .resources = [(.resources // [])[] |
      if .resource_type == $type and .physical_id == $id
      then .status = $status | .updated_at = (now | todateiso8601)
      else . end]
  ' "${state_file}" > "${temporary}"
  chmod 600 "${temporary}"
  mv "${temporary}" "${state_file}"
}

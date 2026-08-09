#!/usr/bin/env bash

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLANNER="${ROOT_DIR}/scripts/find-free-subnet-cidrs.js"

actual="$(node "${PLANNER}" 10.72.0.0/20 6 '10.72.0.0/24,10.72.3.0/24')"
expected='10.72.1.0/24,10.72.2.0/24,10.72.4.0/24,10.72.5.0/24,10.72.6.0/24,10.72.7.0/24'
[[ "${actual}" == "${expected}" ]] || {
  printf 'unexpected free-subnet selection: %s\n' "${actual}" >&2
  exit 1
}

if node "${PLANNER}" 10.72.0.0/24 6 '' >/dev/null 2>&1; then
  printf 'planner accepted a VPC that cannot fit the complete family\n' >&2
  exit 1
fi

if node "${PLANNER}" invalid 1 '' >/dev/null 2>&1; then
  printf 'planner accepted an invalid VPC CIDR\n' >&2
  exit 1
fi

printf 'subnet planning tests passed\n'

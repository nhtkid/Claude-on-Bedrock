#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECKER="${ROOT_DIR}/scripts/check-prerequisites.sh"
DEPLOYER="${ROOT_DIR}/deploy.sh"
TEST_TEMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-prerequisites.XXXXXX")"
trap 'rm -rf "${TEST_TEMP}"' EXIT

passed=0
failed=0

pass() {
  printf '  ok   - %s\n' "$1"
  passed=$((passed + 1))
}

fail() {
  printf '  fail - %s\n' "$1" >&2
  failed=$((failed + 1))
}

printf 'prerequisites.test.sh\n'

if output="$(env PREREQUISITE_COMMANDS=sh PREREQUISITE_OS_OVERRIDE=Linux \
    "${CHECKER}" --check-only 2>&1)" \
    && [[ "${output}" == *"prerequisites are ready"* ]]; then
  pass "check-only succeeds when every requested command is available"
else
  fail "check-only succeeds when every requested command is available"
fi

set +e
output="$(env PREREQUISITE_COMMANDS=claude_gateway_missing_tool PREREQUISITE_OS_OVERRIDE=Linux \
  "${CHECKER}" --check-only 2>&1)"
status=$?
set -e
if [[ "${status}" -eq 1 && "${output}" == *"missing  claude_gateway_missing_tool"* \
    && "${output}" == *"package manager"* ]]; then
  pass "check-only reports a missing Linux command without installation"
else
  fail "check-only reports a missing Linux command without installation"
fi

printf '%s\n' '#!/bin/sh' 'printf "v18.20.0\\n"' > "${TEST_TEMP}/node"
chmod +x "${TEST_TEMP}/node"
set +e
output="$(env PATH="${TEST_TEMP}:/usr/bin:/bin" PREREQUISITE_COMMANDS=node \
  PREREQUISITE_OS_OVERRIDE=Linux "${CHECKER}" --check-only 2>&1)"
status=$?
set -e
if [[ "${status}" -eq 1 && "${output}" == *"outdated Node.js v18.20.0"* ]]; then
  pass "Node.js versions below 20 fail precheck"
else
  fail "Node.js versions below 20 fail precheck"
fi

printf '%s\n' '#!/bin/sh' 'exit 0' > "${TEST_TEMP}/brew"
chmod +x "${TEST_TEMP}/brew"
set +e
output="$(printf 'n\n' | env PATH="${TEST_TEMP}:/usr/bin:/bin" \
  PREREQUISITE_COMMANDS=gpg PREREQUISITE_OS_OVERRIDE=Darwin "${CHECKER}" 2>&1)"
status=$?
set -e
if [[ "${status}" -eq 1 && "${output}" == *"install gnupg"* \
    && "${output}" == *"installation declined"* ]]; then
  pass "macOS shows its Homebrew plan and honors a declined prompt"
else
  fail "macOS shows its Homebrew plan and honors a declined prompt"
fi

config_path="${TEST_TEMP}/should-not-exist.env"
set +e
output="$(env CONFIG_FILE="${config_path}" NON_INTERACTIVE=true \
  PREREQUISITE_COMMANDS=claude_gateway_missing_tool PREREQUISITE_OS_OVERRIDE=Linux \
  "${DEPLOYER}" 2>&1)"
status=$?
set -e
if [[ "${status}" -eq 1 && ! -e "${config_path}" \
    && "${output}" == *"prerequisites are not ready"* ]]; then
  pass "deployer stops before creating configuration when precheck fails"
else
  fail "deployer stops before creating configuration when precheck fails"
fi

printf '\nprerequisites.test.sh: %d passed, %d failed\n' "${passed}" "${failed}"
[[ "${failed}" -eq 0 ]]

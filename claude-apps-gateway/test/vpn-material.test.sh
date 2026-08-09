#!/usr/bin/env bash

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/claude-gateway-vpn-test.XXXXXX")"
trap '[[ "${TEST_DIR}" == *claude-gateway-vpn-test.* ]] && rm -rf "${TEST_DIR}"' EXIT

"${ROOT_DIR}/scripts/generate-vpn-material.sh" "${TEST_DIR}/vpn" demo-vpn.local >/dev/null
openssl verify -CAfile "${TEST_DIR}/vpn/vpn-ca.crt" \
  "${TEST_DIR}/vpn/vpn-server.crt" "${TEST_DIR}/vpn/vpn-client.crt" >/dev/null

printf 'client\nremote cvpn-endpoint-123.prod.clientvpn.ap-southeast-2.amazonaws.com 443\n' > "${TEST_DIR}/base.ovpn"
"${ROOT_DIR}/scripts/assemble-vpn-profile.sh" "${TEST_DIR}/base.ovpn" \
  "${TEST_DIR}/vpn/vpn-client.crt" "${TEST_DIR}/vpn/vpn-client.key" "${TEST_DIR}/ready.ovpn"
rg -q '^remote random-string\.cvpn-endpoint-' "${TEST_DIR}/ready.ovpn"
rg -q '^<cert>$' "${TEST_DIR}/ready.ovpn"
rg -q '^<key>$' "${TEST_DIR}/ready.ovpn"

fingerprint="$("${ROOT_DIR}/scripts/generate-private-tls.sh" \
  "${TEST_DIR}/tls" gateway.claude.internal admin.claude.internal)"
[[ "${fingerprint}" =~ ^([0-9A-F]{2}:){31}[0-9A-F]{2}$ ]]
openssl verify -CAfile "${TEST_DIR}/tls/gateway-ca.crt" "${TEST_DIR}/tls/gateway-server.crt" >/dev/null

printf 'vpn material tests passed\n'

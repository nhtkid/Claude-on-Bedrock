#!/usr/bin/env bash
# Generate a dedicated mutual-TLS CA, server certificate and client identity.

set -euo pipefail

OUTPUT_DIR="${1:?Usage: generate-vpn-material.sh OUTPUT_DIR [SERVER_NAME]}"
SERVER_NAME="${2:-claude-gateway-vpn.local}"
mkdir -p "${OUTPUT_DIR}"
chmod 700 "${OUTPUT_DIR}"

CA_KEY="${OUTPUT_DIR}/vpn-ca.key"
CA_CERT="${OUTPUT_DIR}/vpn-ca.crt"
SERVER_KEY="${OUTPUT_DIR}/vpn-server.key"
SERVER_CSR="${OUTPUT_DIR}/vpn-server.csr"
SERVER_CERT="${OUTPUT_DIR}/vpn-server.crt"
CLIENT_KEY="${OUTPUT_DIR}/vpn-client.key"
CLIENT_CSR="${OUTPUT_DIR}/vpn-client.csr"
CLIENT_CERT="${OUTPUT_DIR}/vpn-client.crt"

if [[ ! -s "${CA_KEY}" || ! -s "${CA_CERT}" ]]; then
  openssl genrsa -out "${CA_KEY}" 4096 >/dev/null 2>&1
  openssl req -x509 -new -sha256 -days 825 -key "${CA_KEY}" -out "${CA_CERT}" \
    -subj '/CN=Claude Apps Gateway VPN Client Root'
fi
if [[ ! -s "${SERVER_KEY}" || ! -s "${SERVER_CERT}" ]]; then
  openssl genrsa -out "${SERVER_KEY}" 2048 >/dev/null 2>&1
  openssl req -new -key "${SERVER_KEY}" -out "${SERVER_CSR}" -subj "/CN=${SERVER_NAME}"
  openssl x509 -req -sha256 -days 825 -in "${SERVER_CSR}" -CA "${CA_CERT}" \
    -CAkey "${CA_KEY}" -CAcreateserial -out "${SERVER_CERT}" \
    -extfile <(printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "${SERVER_NAME}")
fi
if [[ ! -s "${CLIENT_KEY}" || ! -s "${CLIENT_CERT}" ]]; then
  openssl genrsa -out "${CLIENT_KEY}" 2048 >/dev/null 2>&1
  openssl req -new -key "${CLIENT_KEY}" -out "${CLIENT_CSR}" -subj '/CN=claude-gateway-demo-client'
  openssl x509 -req -sha256 -days 825 -in "${CLIENT_CSR}" -CA "${CA_CERT}" \
    -CAkey "${CA_KEY}" -CAcreateserial -out "${CLIENT_CERT}" \
    -extfile <(printf 'extendedKeyUsage=clientAuth\n')
fi

chmod 600 "${CA_KEY}" "${SERVER_KEY}" "${CLIENT_KEY}"
openssl verify -CAfile "${CA_CERT}" "${SERVER_CERT}" "${CLIENT_CERT}" >/dev/null
printf 'VPN certificate material is ready in %s\n' "${OUTPUT_DIR}"

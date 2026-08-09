#!/usr/bin/env bash
# Generate a private gateway/admin certificate. This CA is deliberately separate
# from the Client VPN CA so the two trust purposes can never be confused.

set -euo pipefail

OUTPUT_DIR="${1:?Usage: generate-private-tls.sh OUTPUT_DIR GATEWAY_HOST ADMIN_HOST}"
GATEWAY_HOST="${2:?Gateway hostname is required}"
ADMIN_HOST="${3:?Admin hostname is required}"
mkdir -p "${OUTPUT_DIR}"
chmod 700 "${OUTPUT_DIR}"

CA_KEY="${OUTPUT_DIR}/gateway-ca.key"
CA_CERT="${OUTPUT_DIR}/gateway-ca.crt"
SERVER_KEY="${OUTPUT_DIR}/gateway-server.key"
SERVER_CSR="${OUTPUT_DIR}/gateway-server.csr"
SERVER_CERT="${OUTPUT_DIR}/gateway-server.crt"

if [[ ! -s "${CA_KEY}" || ! -s "${CA_CERT}" ]]; then
  openssl genrsa -out "${CA_KEY}" 4096 >/dev/null 2>&1
  openssl req -x509 -new -sha256 -days 825 -key "${CA_KEY}" -out "${CA_CERT}" \
    -subj '/CN=Claude Apps Gateway Experimental TLS Root'
fi
if [[ ! -s "${SERVER_KEY}" || ! -s "${SERVER_CERT}" ]]; then
  openssl genrsa -out "${SERVER_KEY}" 2048 >/dev/null 2>&1
  openssl req -new -key "${SERVER_KEY}" -out "${SERVER_CSR}" -subj "/CN=${GATEWAY_HOST}"
  openssl x509 -req -sha256 -days 825 -in "${SERVER_CSR}" -CA "${CA_CERT}" \
    -CAkey "${CA_KEY}" -CAcreateserial -out "${SERVER_CERT}" \
    -extfile <(printf 'subjectAltName=DNS:%s,DNS:%s\nextendedKeyUsage=serverAuth\n' \
      "${GATEWAY_HOST}" "${ADMIN_HOST}")
fi

chmod 600 "${CA_KEY}" "${SERVER_KEY}"
openssl verify -CAfile "${CA_CERT}" "${SERVER_CERT}" >/dev/null
openssl x509 -in "${SERVER_CERT}" -noout -fingerprint -sha256 | sed 's/^sha256 Fingerprint=//;s/^SHA256 Fingerprint=//'

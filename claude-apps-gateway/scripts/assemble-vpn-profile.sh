#!/usr/bin/env bash
# Append the generated client identity to an AWS-exported Client VPN profile.

set -euo pipefail

BASE_CONFIG="${1:?Usage: assemble-vpn-profile.sh BASE_CONFIG CLIENT_CERT CLIENT_KEY OUTPUT}"
CLIENT_CERT="${2:?Client certificate is required}"
CLIENT_KEY="${3:?Client key is required}"
OUTPUT="${4:?Output profile is required}"

{
  sed -E 's/^remote ([^.]+)\./remote random-string.\1./' "${BASE_CONFIG}"
  printf '\n<cert>\n'
  sed -ne '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' "${CLIENT_CERT}"
  printf '</cert>\n<key>\n'
  sed -ne '/-----BEGIN .*PRIVATE KEY-----/,/-----END .*PRIVATE KEY-----/p' "${CLIENT_KEY}"
  printf '</key>\n'
} > "${OUTPUT}"
chmod 600 "${OUTPUT}"

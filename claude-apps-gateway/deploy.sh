#!/usr/bin/env bash
# Stable public entry point for the guided Express/Advanced deployment.

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${ROOT_DIR}/scripts/deploy-gateway.sh" "$@"

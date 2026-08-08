#!/usr/bin/env bash
# Validate deployment-workstation tools and offer a guarded macOS bootstrap.

# macOS still ships Bash 3.2, whose `set -u` handling of declared empty arrays
# differs from newer Bash releases. Keep failure and pipeline strictness while
# retaining native macOS compatibility.
set -eo pipefail

CHECK_ONLY=false
case "${1:-}" in
  "") ;;
  --check-only) CHECK_ONLY=true ;;
  --help)
    printf 'Usage: %s [--check-only]\n' "$0"
    printf '  --check-only  Report problems without offering installation or launching Docker.\n'
    exit 0
    ;;
  *)
    printf 'ERROR: Unknown option: %s\n' "$1" >&2
    exit 2
    ;;
esac

OS_NAME="${PREREQUISITE_OS_OVERRIDE:-$(uname -s)}"
NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
REQUIRED_COMMANDS_TEXT="${PREREQUISITE_COMMANDS:-aws az curl docker gpg jq node npm npx openssl uuidgen}"
read -r -a REQUIRED_COMMANDS <<< "${REQUIRED_COMMANDS_TEXT}"

MISSING_COMMANDS=()
INSTALL_FORMULAE=()
UNSUPPORTED_COMMANDS=()
NODE_OUTDATED=false
NODE_FORMULA_NEEDED=false
DOCKER_CASK_NEEDED=false

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

is_required() {
  local wanted="$1" item
  for item in "${REQUIRED_COMMANDS[@]}"; do
    [[ "${item}" == "${wanted}" ]] && return 0
  done
  return 1
}

append_unique() {
  local candidate="$1" existing
  for existing in "${INSTALL_FORMULAE[@]}"; do
    [[ "${existing}" == "${candidate}" ]] && return
  done
  INSTALL_FORMULAE+=("${candidate}")
}

collect_issues() {
  local command_name version numeric major
  MISSING_COMMANDS=()
  NODE_OUTDATED=false

  for command_name in "${REQUIRED_COMMANDS[@]}"; do
    if ! command -v "${command_name}" >/dev/null 2>&1; then
      MISSING_COMMANDS+=("${command_name}")
    fi
  done

  if is_required node && command -v node >/dev/null 2>&1; then
    version="$(node --version 2>/dev/null || true)"
    numeric="${version#v}"
    major="${numeric%%.*}"
    if [[ ! "${major}" =~ ^[0-9]+$ ]] || (( major < 20 )); then
      NODE_OUTDATED=true
    fi
  fi
}

print_issue_report() {
  local command_name
  printf '\nDeployment workstation prerequisite check\n'
  for command_name in "${REQUIRED_COMMANDS[@]}"; do
    if command -v "${command_name}" >/dev/null 2>&1; then
      printf '  ok       %s\n' "${command_name}"
    else
      printf '  missing  %s\n' "${command_name}"
    fi
  done
  if [[ "${NODE_OUTDATED}" == "true" ]]; then
    printf '  outdated Node.js %s; version 20 or later is required\n' "$(node --version 2>/dev/null || printf 'unknown')"
  fi
  printf '\n'
}

prepare_macos_install_plan() {
  local command_name
  INSTALL_FORMULAE=()
  UNSUPPORTED_COMMANDS=()
  NODE_FORMULA_NEEDED=false
  DOCKER_CASK_NEEDED=false

  for command_name in "${MISSING_COMMANDS[@]}"; do
    case "${command_name}" in
      aws) append_unique awscli ;;
      az) append_unique azure-cli ;;
      gpg) append_unique gnupg ;;
      jq) append_unique jq ;;
      node|npm|npx) NODE_FORMULA_NEEDED=true ;;
      docker) DOCKER_CASK_NEEDED=true ;;
      *) UNSUPPORTED_COMMANDS+=("${command_name}") ;;
    esac
  done
  [[ "${NODE_OUTDATED}" == "true" ]] && NODE_FORMULA_NEEDED=true
  return 0
}

print_manual_guidance() {
  local command_name
  if [[ "${OS_NAME}" == "Darwin" ]]; then
    if ! command -v brew >/dev/null 2>&1; then
      printf 'Install Homebrew from https://brew.sh, then rerun ./deploy.sh.\n' >&2
    else
      printf 'Rerun ./deploy.sh to be offered installation of supported packages through Homebrew.\n' >&2
    fi
    if [[ "${#UNSUPPORTED_COMMANDS[@]}" -gt 0 ]]; then
      printf 'Install these macOS command-line tools manually and rerun:' >&2
      for command_name in "${UNSUPPORTED_COMMANDS[@]}"; do
        printf ' %s' "${command_name}" >&2
      done
      printf '\n' >&2
    fi
  else
    printf 'Install the missing commands with your operating system package manager, then rerun ./deploy.sh.\n' >&2
    printf 'Required tool families: AWS CLI, Azure CLI, Docker, GnuPG, jq, Node.js 20+, curl, OpenSSL, and uuidgen.\n' >&2
  fi
}

confirm_install() {
  local answer
  printf 'Install the supported missing prerequisites with Homebrew? [y/N]: '
  if ! IFS= read -r answer; then
    answer=""
  fi
  [[ "${answer}" =~ ^[Yy]$ ]]
}

install_macos_tools() {
  local brew_bin
  brew_bin="$(command -v brew)"

  printf 'Homebrew installation plan:\n'
  if [[ "${#INSTALL_FORMULAE[@]}" -gt 0 ]]; then
    printf '  %s install' "${brew_bin}"
    printf ' %s' "${INSTALL_FORMULAE[@]}"
    printf '\n'
  fi
  if [[ "${NODE_FORMULA_NEEDED}" == "true" ]]; then
    printf '  install or upgrade Homebrew Node.js\n'
  fi
  if [[ "${DOCKER_CASK_NEEDED}" == "true" ]]; then
    printf '  %s install --cask docker-desktop\n' "${brew_bin}"
  fi

  confirm_install || fail "Prerequisite installation declined. No deployment changes were made."

  if [[ "${#INSTALL_FORMULAE[@]}" -gt 0 ]]; then
    "${brew_bin}" install "${INSTALL_FORMULAE[@]}"
  fi
  if [[ "${NODE_FORMULA_NEEDED}" == "true" ]]; then
    if "${brew_bin}" list --formula node >/dev/null 2>&1; then
      "${brew_bin}" upgrade node || "${brew_bin}" reinstall node
    else
      "${brew_bin}" install node
    fi
  fi
  if [[ "${DOCKER_CASK_NEEDED}" == "true" ]]; then
    "${brew_bin}" install --cask docker-desktop
  fi
  hash -r
}

ensure_docker_daemon() {
  local answer
  is_required docker || return 0
  command -v docker >/dev/null 2>&1 || return 0
  docker info >/dev/null 2>&1 && return

  warn "Docker is installed, but its daemon is not running."
  if [[ "${CHECK_ONLY}" == "true" || "${NON_INTERACTIVE}" == "true" ]]; then
    fail "Start Docker Desktop or another Docker-compatible daemon, then rerun."
  fi
  if [[ "${OS_NAME}" == "Darwin" ]] && command -v open >/dev/null 2>&1 \
      && open -Ra Docker >/dev/null 2>&1; then
    printf 'Open Docker Desktop now? [y/N]: '
    if ! IFS= read -r answer; then
      answer=""
    fi
    if [[ "${answer}" =~ ^[Yy]$ ]]; then
      open -a Docker
      fail "Docker Desktop is starting. Wait until it reports ready, then rerun ./deploy.sh."
    fi
  fi
  fail "Start Docker Desktop or another Docker-compatible daemon, then rerun."
}

collect_issues
if [[ "${#MISSING_COMMANDS[@]}" -gt 0 || "${NODE_OUTDATED}" == "true" ]]; then
  print_issue_report

  if [[ "${OS_NAME}" == "Darwin" ]]; then
    prepare_macos_install_plan
  fi

  if [[ "${CHECK_ONLY}" == "true" || "${NON_INTERACTIVE}" == "true" ]]; then
    print_manual_guidance
    fail "Deployment workstation prerequisites are not ready."
  fi

  if [[ "${OS_NAME}" != "Darwin" ]] || ! command -v brew >/dev/null 2>&1; then
    print_manual_guidance
    fail "Automatic installation is available only on macOS with Homebrew."
  fi

  if [[ "${#INSTALL_FORMULAE[@]}" -eq 0 && "${NODE_FORMULA_NEEDED}" != "true" \
      && "${DOCKER_CASK_NEEDED}" != "true" ]]; then
    print_manual_guidance
    fail "The missing prerequisites require manual installation."
  fi

  install_macos_tools
  collect_issues
  if [[ "${#MISSING_COMMANDS[@]}" -gt 0 || "${NODE_OUTDATED}" == "true" ]]; then
    if [[ "${OS_NAME}" == "Darwin" ]]; then
      prepare_macos_install_plan
    fi
    print_issue_report
    print_manual_guidance
    fail "Some prerequisites remain unavailable after installation. Check PATH and rerun."
  fi
fi

ensure_docker_daemon
info "Deployment workstation prerequisites are ready."

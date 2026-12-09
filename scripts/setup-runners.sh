#!/usr/bin/env bash
set -euo pipefail

# One-click bootstrap & start script for self-hosted GitHub Actions agent runners
# (e.g., architect, implementer, deploy-server) on Linux and macOS.

ROLES_CSV="architect,implementer"
REPO=""
BASE_DIR=""
USE_SERVICE=false
STOP_MODE=false

usage() {
  cat <<'EOF'
Usage: ./scripts/setup-runners.sh [options]

Options:
  --repo <owner/repo>   GitHub repository (default: auto-detected from git origin)
  --roles <csv>         Comma-separated runner roles/labels (default: architect,implementer)
  --dir <path>          Base runner installation directory (default: $HOME/actions-runners/<repo>)
  --service             Install and start runners as systemd/launchd services (uses svc.sh)
  --stop                Stop running runners (background PIDs or installed services)
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --roles) ROLES_CSV="${2:-}"; shift 2 ;;
    --dir) BASE_DIR="${2:-}"; shift 2 ;;
    --service) USE_SERVICE=true; shift ;;
    --stop) STOP_MODE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

detect_repo() {
  local remote_url
  remote_url="$(git remote get-url origin 2>/dev/null || true)"
  if [[ -z "$remote_url" ]]; then
    return 1
  fi
  echo "$remote_url" | sed -E 's#^git@[^:]+:##; s#^https?://[^/]+/##; s#\.git$##'
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' is not installed or not in PATH." >&2
    exit 1
  fi
}

require_cmd gh
require_cmd curl
require_cmd tar
require_cmd uname

if [[ -z "$REPO" ]]; then
  REPO="$(detect_repo || true)"
fi
if [[ -z "$REPO" || "$REPO" != */* ]]; then
  echo "ERROR: Could not determine owner/repo. Pass --repo <owner/repo>." >&2
  exit 1
fi

REPO_NAME="${REPO##*/}"
if [[ -z "$BASE_DIR" ]]; then
  BASE_DIR="${HOME}/actions-runners/${REPO_NAME}"
fi
HOST_SHORT="$(hostname -s 2>/dev/null || hostname)"

IFS=',' read -r -a ROLES <<< "$ROLES_CSV"
if [[ "${#ROLES[@]}" -eq 0 ]]; then
  echo "ERROR: At least one role must be provided via --roles." >&2
  exit 1
fi

if [[ "$STOP_MODE" == "true" ]]; then
  for raw_role in "${ROLES[@]}"; do
    role="$(echo "$raw_role" | tr -d '[:space:]')"
    [[ -z "$role" ]] && continue
    rdir="${BASE_DIR}/${role}"
    if [[ ! -d "$rdir" ]]; then
      echo "==> [${role}] Not installed at ${rdir}; skipping."
      continue
    fi
    if [[ "$USE_SERVICE" == "true" && -f "${rdir}/svc.sh" ]]; then
      echo "==> [${role}] Stopping service..."
      (cd "$rdir" && sudo ./svc.sh stop) || true
    elif [[ -f "${rdir}/runner.pid" ]]; then
      pid="$(cat "${rdir}/runner.pid" 2>/dev/null || true)"
      if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        echo "==> [${role}] Stopping background runner PID ${pid}..."
        kill "$pid" || true
      fi
      rm -f "${rdir}/runner.pid"
    else
      echo "==> [${role}] No active PID file found."
    fi
  done
  exit 0
fi

if ! gh auth status >/dev/null 2>&1; then
  echo "ERROR: gh CLI is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

detect_platform() {
  local os_raw arch_raw os arch
  os_raw="$(uname -s)"
  arch_raw="$(uname -m)"
  case "$os_raw" in
    Linux) os="linux" ;;
    Darwin) os="osx" ;;
    *) echo "ERROR: Unsupported OS: ${os_raw}" >&2; exit 1 ;;
  esac
  case "$arch_raw" in
    x86_64|amd64) arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) echo "ERROR: Unsupported architecture: ${arch_raw}" >&2; exit 1 ;;
  esac
  echo "${os}-${arch}"
}

PLATFORM="$(detect_platform)"
RUNNER_TAG="$(gh api repos/actions/runner/releases/latest --jq .tag_name)"
RUNNER_VER="${RUNNER_TAG#v}"
ARCHIVE_NAME="actions-runner-${PLATFORM}-${RUNNER_VER}.tar.gz"
ARCHIVE_URL="https://github.com/actions/runner/releases/download/${RUNNER_TAG}/${ARCHIVE_NAME}"
CACHE_DIR="${BASE_DIR}/.cache"
ARCHIVE_PATH="${CACHE_DIR}/${ARCHIVE_NAME}"

mkdir -p "$BASE_DIR" "$CACHE_DIR"

ensure_archive() {
  if [[ -f "$ARCHIVE_PATH" ]]; then
    echo "==> Using cached runner archive: ${ARCHIVE_PATH}"
    return 0
  fi
  echo "==> Downloading ${ARCHIVE_URL}..."
  curl -fsSL -o "${ARCHIVE_PATH}.tmp" "$ARCHIVE_URL"
  mv "${ARCHIVE_PATH}.tmp" "$ARCHIVE_PATH"
}

echo "==> Repository: ${REPO}"
echo "==> Base directory: ${BASE_DIR}"
echo "==> Roles: ${ROLES[*]}"

for raw_role in "${ROLES[@]}"; do
  role="$(echo "$raw_role" | tr -d '[:space:]')"
  [[ -z "$role" ]] && continue
  rdir="${BASE_DIR}/${role}"
  rname="${HOST_SHORT}-${REPO_NAME}-${role}"

  if [[ ! -f "${rdir}/.runner" ]]; then
    ensure_archive
    mkdir -p "$rdir"
    if [[ ! -f "${rdir}/config.sh" ]]; then
      echo "==> [${role}] Extracting runner into ${rdir}..."
      tar xzf "$ARCHIVE_PATH" -C "$rdir"
    fi

    echo "==> [${role}] Requesting registration token for ${REPO}..."
    reg_token="$(gh api -X POST "repos/${REPO}/actions/runners/registration-token" --jq .token)"

    echo "==> [${role}] Configuring runner '${rname}' (labels: self-hosted,${role})..."
    (
      cd "$rdir"
      ./config.sh \
        --unattended \
        --replace \
        --url "https://github.com/${REPO}" \
        --token "$reg_token" \
        --name "$rname" \
        --labels "self-hosted,${role}"
    )
  else
    echo "==> [${role}] Already configured at ${rdir} (reusing existing registration)."
  fi

  if [[ "$USE_SERVICE" == "true" ]]; then
    echo "==> [${role}] Installing & starting system service..."
    (
      cd "$rdir"
      sudo ./svc.sh install
      sudo ./svc.sh start
      sudo ./svc.sh status || true
    )
  else
    existing_pid="$(cat "${rdir}/runner.pid" 2>/dev/null || true)"
    if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null; then
      echo "==> [${role}] Already running (PID ${existing_pid})."
    else
      echo "==> [${role}] Starting background runner..."
      (
        cd "$rdir"
        nohup ./run.sh > "${rdir}/runner.log" 2>&1 &
        echo $! > "${rdir}/runner.pid"
      )
      echo "==> [${role}] Started PID $(cat "${rdir}/runner.pid") (log: ${rdir}/runner.log)"
    fi
  fi
done

echo ""
echo "==> Runner summary (${REPO}):"
for raw_role in "${ROLES[@]}"; do
  role="$(echo "$raw_role" | tr -d '[:space:]')"
  [[ -z "$role" ]] && continue
  rdir="${BASE_DIR}/${role}"
  if [[ "$USE_SERVICE" == "true" ]]; then
    echo "  - ${role}: service active (${rdir})"
  else
    pid="$(cat "${rdir}/runner.pid" 2>/dev/null || echo "none")"
    echo "  - ${role}: PID ${pid} | log: ${rdir}/runner.log"
  fi
done

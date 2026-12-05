#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Sukoon @ NITSRI - Friendly VM Deployment Script
#
# Pulls the latest code from a chosen Git repository & branch, builds only the
# Docker services you want updated, safely runs database migrations/backups, and
# brings the whole stack back up with live health checks.
#
# Run interactively with no arguments:
#   ./deploy/scripts/deploy.sh
#
# Or run non-interactively using flags (see --help).
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# Defaults (resolved dynamically after inspecting git)
DEFAULT_REMOTE_URL="https://github.com/Abdus-Samad-Saiyed/sukoon-nitsri.git"
DEFAULT_BRANCH="nit-srinagar"

REPO_INPUT=""
BRANCH=""
SCOPE=""            # all | backend | frontend | config
DO_BACKUP=""        # yes | no
DO_MIGRATE=""       # yes | no
DO_BOOTSTRAP=""     # yes | no
NO_CACHE=""         # yes | no
DO_PRUNE=""         # yes | no
SKIP_PULL="no"
AUTO_YES="no"

DC=(docker compose)
DOCKER_CMD=(docker)
SUDO_CMD=""

# Colors when running in an interactive terminal
if [ -t 1 ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_CYAN="" C_GREEN="" C_YELLOW="" C_RED=""
fi

info()    { printf "%s[INFO]%s %s\n" "${C_CYAN}" "${C_RESET}" "$*"; }
success() { printf "%s[ OK ]%s %s\n" "${C_GREEN}" "${C_RESET}" "$*"; }
warn()    { printf "%s[WARN]%s %s\n" "${C_YELLOW}" "${C_RESET}" "$*"; }
error()   { printf "%s[ERR ]%s %s\n" "${C_RED}" "${C_RESET}" "$*" >&2; }
header()  { printf "\n%s=== %s ===%s\n" "${C_BOLD}${C_CYAN}" "$*" "${C_RESET}"; }

usage() {
  cat <<'EOF'
Sukoon @ NITSRI - Deployment Helper

Usage:
  ./deploy/scripts/deploy.sh [options]

If run without options in a terminal, you will be guided step by step with
plain-English questions and safe defaults (just press Enter to accept).

Options:
  --repo <url|remote>   Git repository URL or remote name to pull from
                        (default: current 'origin' remote)
  --branch <name>       Branch to pull and deploy (default: current branch)
  --skip-pull           Skip git pull and deploy the code already on disk
  --scope <name>        What to rebuild:
                          all       Everything (Backend, Admin, Student, Counsellor)
                          backend   Backend API, Celery & Django Admin only
                          frontend  Student & Counsellor web apps only
                          config    Gateway Nginx & portal landing page only (instant)
  --no-backup           Skip pre-deployment PostgreSQL backup
  --migrate             Run Django database migrations before starting app
  --no-migrate          Skip Django database migrations
  --bootstrap           Run first-time tenant setup (new empty server only!)
  --no-cache            Clean rebuild without Docker layer cache (slower)
  --prune               Remove old unused Docker images after deploy
  --no-prune            Keep old Docker images after deploy
  -y, --yes             Run non-interactively using defaults + provided flags
  -h, --help            Show this help text and exit

Examples:
  # Guided interactive deployment on the VM
  ./deploy/scripts/deploy.sh

  # Quick unattended full update from the default repo & branch
  ./deploy/scripts/deploy.sh -y --scope all

  # Pull from a fork and rebuild only the Student & Counsellor web apps
  ./deploy/scripts/deploy.sh --repo https://github.com/user/sukoon-nitsri.git --branch main --scope frontend -y
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)       REPO_INPUT="${2:?--repo requires a value}"; shift 2 ;;
      --branch)     BRANCH="${2:?--branch requires a value}"; shift 2 ;;
      --skip-pull)  SKIP_PULL="yes"; shift ;;
      --scope)      SCOPE="${2:?--scope requires a value}"; shift 2 ;;
      --no-backup)  DO_BACKUP="no"; shift ;;
      --backup)     DO_BACKUP="yes"; shift ;;
      --migrate)    DO_MIGRATE="yes"; shift ;;
      --no-migrate) DO_MIGRATE="no"; shift ;;
      --bootstrap)  DO_BOOTSTRAP="yes"; shift ;;
      --no-cache)   NO_CACHE="yes"; shift ;;
      --prune)      DO_PRUNE="yes"; shift ;;
      --no-prune)   DO_PRUNE="no"; shift ;;
      -y|--yes)     AUTO_YES="yes"; shift ;;
      -h|--help)    usage; exit 0 ;;
      *)
        error "Unknown option: $1"
        echo "Run '$0 --help' to see available options." >&2
        exit 1
        ;;
    esac
  done

  if [ -n "${SCOPE}" ]; then
    case "${SCOPE}" in
      all|backend|frontend|config) ;;
      *)
        error "Invalid --scope '${SCOPE}'. Choose one of: all, backend, frontend, config."
        exit 1
        ;;
    esac
  fi
}

ask_text() {
  local prompt="$1"
  local default="$2"
  local reply=""
  printf "%s%s%s [%s]: " "${C_BOLD}" "${prompt}" "${C_RESET}" "${default}" >&2
  read -r reply
  if [ -z "${reply}" ]; then
    printf "%s" "${default}"
  else
    printf "%s" "${reply}"
  fi
}

ask_yes_no() {
  local prompt="$1"
  local default="$2"   # yes or no
  local hint="y/N"
  [ "${default}" = "yes" ] && hint="Y/n"

  local reply=""
  while true; do
    printf "%s%s%s [%s]: " "${C_BOLD}" "${prompt}" "${C_RESET}" "${hint}" >&2
    read -r reply
    reply="$(printf "%s" "${reply}" | tr '[:upper:]' '[:lower:]')"
    if [ -z "${reply}" ]; then
      printf "%s" "${default}"
      return 0
    fi
    case "${reply}" in
      y|yes) printf "yes"; return 0 ;;
      n|no)  printf "no"; return 0 ;;
      *) warn "Please answer yes (y) or no (n)." >&2 ;;
    esac
  done
}

detect_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    error "Docker is not installed or not in PATH."
    exit 1
  fi

  if docker info >/dev/null 2>&1; then
    DC=(docker compose)
    DOCKER_CMD=(docker)
    SUDO_CMD=""
  elif command -v sudo >/dev/null 2>&1 && sudo docker info >/dev/null 2>&1; then
    DC=(sudo docker compose)
    DOCKER_CMD=(sudo docker)
    SUDO_CMD="sudo"
    info "Using 'sudo' for Docker commands."
  else
    error "Cannot access the Docker daemon. Ensure Docker is running and you have permission (or sudo)."
    exit 1
  fi

  if ! "${DC[@]}" version >/dev/null 2>&1; then
    error "'docker compose' plugin is required."
    exit 1
  fi
}

rand_hex() {
  local bytes="$1"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "${bytes}"
  else
    head -c "${bytes}" /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

set_env_var() {
  local file="$1"
  local key="$2"
  local val="$3"
  local tmp_file
  tmp_file="$(mktemp)"

  local formatted="${val}"
  if [[ "${val}" == *[[:space:]]* ]] && [[ "${val}" != \"*\" ]]; then
    formatted="\"${val}\""
  fi

  if grep -qE "^${key}=" "${file}" 2>/dev/null; then
    awk -v k="${key}" -v v="${formatted}" '
      BEGIN { done = 0 }
      $0 ~ ("^" k "=") && !done { print k "=" v; done = 1; next }
      { print }
    ' "${file}" > "${tmp_file}"
  else
    cat "${file}" > "${tmp_file}"
    printf "\n%s=%s\n" "${key}" "${formatted}" >> "${tmp_file}"
  fi

  mv "${tmp_file}" "${file}"
}

ensure_env_config() {
  local env_file="${REPO_DIR}/.env"

  if [ ! -f "${env_file}" ]; then
    if [ -f "${REPO_DIR}/deploy/.env.example" ]; then
      cp "${REPO_DIR}/deploy/.env.example" "${env_file}"
      success "Created ${env_file} from deploy/.env.example."
    else
      touch "${env_file}"
      warn "Created empty ${env_file}; populating Sukoon defaults."
    fi
  fi

  set -a
  # shellcheck disable=SC1091
  . "${env_file}"
  set +a

  local changed=0

  # Core Django secret
  if [ -z "${DJANGOSECRET_KEY:-}" ] || [ "${DJANGOSECRET_KEY:-}" = "changeme" ] || [[ "${DJANGOSECRET_KEY:-}" == changeme* ]]; then
    DJANGOSECRET_KEY="$(rand_hex 32)"
    set_env_var "${env_file}" "DJANGOSECRET_KEY" "${DJANGOSECRET_KEY}"
    info "Generated random DJANGOSECRET_KEY in .env."
    changed=1
  fi

  # LiveKit API key + 48-char secret (required by --config /etc/livekit.yaml)
  if [ -z "${LIVEKIT_API_KEY:-}" ] || [ "${LIVEKIT_API_KEY:-}" = "devkey" ] || [[ "${LIVEKIT_API_KEY:-}" == changeme* ]]; then
    LIVEKIT_API_KEY="sukoon_$(rand_hex 6)"
    set_env_var "${env_file}" "LIVEKIT_API_KEY" "${LIVEKIT_API_KEY}"
    info "Generated random LIVEKIT_API_KEY in .env."
    changed=1
  fi

  if [ -z "${LIVEKIT_API_SECRET:-}" ] || [ "${#LIVEKIT_API_SECRET}" -lt 32 ] || [ "${LIVEKIT_API_SECRET:-}" = "secret" ] || [[ "${LIVEKIT_API_SECRET:-}" == changeme* ]]; then
    LIVEKIT_API_SECRET="$(rand_hex 24)"
    set_env_var "${env_file}" "LIVEKIT_API_SECRET" "${LIVEKIT_API_SECRET}"
    info "Generated random 48-char LIVEKIT_API_SECRET in .env."
    changed=1
  fi

  # Only generate DB password automatically on a brand new Postgres volume.
  # postgres_data is chmod 0700 owned by uid 999, so an unreadable dir also
  # means an initialized database exists and must keep its existing password.
  local pg_dir="${REPO_DIR}/data/postgres_data"
  local pg_initialized="no"
  if [ -d "${pg_dir}" ]; then
    if [ ! -r "${pg_dir}" ] || [ -n "$(ls -A "${pg_dir}" 2>/dev/null || true)" ]; then
      pg_initialized="yes"
    fi
  fi
  if [ "${pg_initialized}" = "no" ]; then
    if [ -z "${DATABASE_PASSWORD:-}" ] || [ "${DATABASE_PASSWORD:-}" = "hcw" ]; then
      DATABASE_PASSWORD="$(rand_hex 16)"
      set_env_var "${env_file}" "DATABASE_PASSWORD" "${DATABASE_PASSWORD}"
      info "Generated random DATABASE_PASSWORD for new database."
      changed=1
    fi
  fi

  # Standard Sukoon defaults & old subpath migration
  local domain="${TENANT_PRIMARY_DOMAIN:-sukoon.campus-nexus.online}"
  if [ -z "${TENANT_SCHEMA:-}" ]; then
    set_env_var "${env_file}" "TENANT_SCHEMA" "sukoon"
    changed=1
  fi
  if [ -z "${TENANT_NAME:-}" ]; then
    set_env_var "${env_file}" "TENANT_NAME" "Sukoon @ NITSRI"
    changed=1
  fi
  if [ -z "${TENANT_PRIMARY_DOMAIN:-}" ]; then
    set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain}"
    changed=1
  fi
  if [ -z "${PRACTITIONER_BASE_URL:-}" ] || [[ "${PRACTITIONER_BASE_URL:-}" == */practitioner ]]; then
    set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "https://${domain}/counsellor"
    info "Set PRACTITIONER_BASE_URL to https://${domain}/counsellor."
    changed=1
  fi
  if [ -z "${PATIENT_BASE_URL:-}" ] || [[ "${PATIENT_BASE_URL:-}" == */patient ]]; then
    set_env_var "${env_file}" "PATIENT_BASE_URL" "https://${domain}/student"
    info "Set PATIENT_BASE_URL to https://${domain}/student."
    changed=1
  fi
  if [ -z "${LIVEKIT_URL:-}" ]; then
    set_env_var "${env_file}" "LIVEKIT_URL" "https://lk.campus-nexus.online"
    changed=1
  fi
  if [ -z "${DEFAULT_TIME_ZONE:-}" ]; then
    set_env_var "${env_file}" "DEFAULT_TIME_ZONE" "Asia/Kolkata"
    changed=1
  fi
  if [ -z "${CSRF_TRUSTED_ORIGINS:-}" ]; then
    set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "https://${domain}"
    changed=1
  fi
  if [ -z "${ALLOWED_HOSTS:-}" ]; then
    set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain},localhost,127.0.0.1"
    changed=1
  fi
  if [ -z "${DEBUG:-}" ]; then
    set_env_var "${env_file}" "DEBUG" "False"
    changed=1
  fi
  if [ -z "${GATEWAY_PORT:-}" ]; then
    set_env_var "${env_file}" "GATEWAY_PORT" "8090"
    changed=1
  fi

  chmod 600 "${env_file}" 2>/dev/null || true

  if [ "${changed}" -eq 1 ]; then
    set -a
    # shellcheck disable=SC1091
    . "${env_file}"
    set +a
    success "Updated ${env_file} with generated keys and Sukoon defaults."
  fi
}

preflight() {
  header "Checking server environment"
  cd "${REPO_DIR}"

  if ! command -v git >/dev/null 2>&1; then
    error "Git is not installed."
    exit 1
  fi

  detect_docker

  # Detect current repo & branch defaults
  local current_remote current_branch
  current_remote="$(git remote get-url origin 2>/dev/null || echo "${DEFAULT_REMOTE_URL}")"
  current_branch="$(git symbolic-ref --short HEAD 2>/dev/null || echo "${DEFAULT_BRANCH}")"

  DEFAULT_REMOTE_URL="${current_remote}"
  DEFAULT_BRANCH="${current_branch}"

  ensure_env_config

  # Uploads volume ownership check (containers run as uid 1000)
  mkdir -p "${REPO_DIR}/data/uploads" "${REPO_DIR}/data/backups"
  if [ "$(stat -c '%u' "${REPO_DIR}/data/uploads" 2>/dev/null || echo 1000)" != "1000" ]; then
    info "Setting uploads directory ownership for container user (uid 1000)..."
    ${SUDO_CMD} chown -R 1000:1000 "${REPO_DIR}/data/uploads"
  fi

  # Free disk check (warn below 4 GB free on /)
  local avail_kb avail_gb
  avail_kb="$(df -Pk "${REPO_DIR}" | awk 'NR==2 {print $4}')"
  avail_gb="$(( avail_kb / 1024 / 1024 ))"
  info "Repository folder : ${REPO_DIR}"
  info "Free disk space   : ${avail_gb} GB available"
  if [ "${avail_gb}" -lt 4 ]; then
    warn "Low disk space (${avail_gb} GB free). Docker builds may fail if disk fills up."
  fi
}

db_is_running() {
  "${DC[@]}" ps --status running --services 2>/dev/null | grep -qx "db"
}

prompt_options() {
  # Interactive mode when not -y and stdin is a terminal
  if [ "${AUTO_YES}" != "yes" ] && [ -t 0 ]; then
    header "Deployment Settings (press Enter to keep defaults)"

    if [ "${SKIP_PULL}" != "yes" ] && [ -z "${REPO_INPUT}" ]; then
      echo "${C_DIM}Leave blank to pull from your current configured repository.${C_RESET}"
      REPO_INPUT="$(ask_text "Repository URL (or git remote name)" "${DEFAULT_REMOTE_URL}")"
    fi

    if [ "${SKIP_PULL}" != "yes" ] && [ -z "${BRANCH}" ]; then
      BRANCH="$(ask_text "Branch name to deploy" "${DEFAULT_BRANCH}")"
    fi

    if [ -z "${SCOPE}" ]; then
      echo ""
      printf "%sWhat would you like to rebuild and update?%s\n" "${C_BOLD}" "${C_RESET}"
      echo "  1) Everything (Full update: Backend, Admin, Student app, Counsellor app)"
      echo "  2) Backend & Admin only (Django API, Celery worker, Admin portal)"
      echo "  3) Web apps only (Student & Counsellor frontends)"
      echo "  4) Config / Portal landing page only (Instant, no Docker builds)"
      local choice=""
      while true; do
        printf "%sChoose [1-4]%s [1]: " "${C_BOLD}" "${C_RESET}"
        read -r choice
        choice="${choice:-1}"
        case "${choice}" in
          1) SCOPE="all"; break ;;
          2) SCOPE="backend"; break ;;
          3) SCOPE="frontend"; break ;;
          4) SCOPE="config"; break ;;
          *) warn "Enter a number from 1 to 4." ;;
        esac
      done
    fi

    echo ""
    if [ -z "${DO_BACKUP}" ]; then
      if db_is_running; then
        DO_BACKUP="$(ask_yes_no "Create a database backup before updating?" "yes")"
      else
        DO_BACKUP="no"
      fi
    fi

    if [ -z "${DO_MIGRATE}" ]; then
      if [ "${SCOPE}" = "all" ] || [ "${SCOPE}" = "backend" ]; then
        DO_MIGRATE="$(ask_yes_no "Run database schema migrations after building?" "yes")"
      else
        DO_MIGRATE="$(ask_yes_no "Run database schema migrations?" "no")"
      fi
    fi

    if [ -z "${DO_BOOTSTRAP}" ]; then
      DO_BOOTSTRAP="$(ask_yes_no "Run first-time tenant setup? (ONLY for brand new empty DB)" "no")"
    fi

    if [ -z "${NO_CACHE}" ] && [ "${SCOPE}" != "config" ]; then
      NO_CACHE="$(ask_yes_no "Clean rebuild without Docker cache? (Slower; only if builds look stale)" "no")"
    fi

    if [ -z "${DO_PRUNE}" ] && [ "${SCOPE}" != "config" ]; then
      DO_PRUNE="$(ask_yes_no "Clean up unused old Docker images afterward to save disk space?" "yes")"
    fi
  fi

  # Fill any remaining unset flags with safe defaults
  REPO_INPUT="${REPO_INPUT:-${DEFAULT_REMOTE_URL}}"
  BRANCH="${BRANCH:-${DEFAULT_BRANCH}}"
  SCOPE="${SCOPE:-all}"
  if [ -z "${DO_BACKUP}" ]; then
    if db_is_running; then DO_BACKUP="yes"; else DO_BACKUP="no"; fi
  fi
  if [ -z "${DO_MIGRATE}" ]; then
    if [ "${SCOPE}" = "all" ] || [ "${SCOPE}" = "backend" ]; then DO_MIGRATE="yes"; else DO_MIGRATE="no"; fi
  fi
  DO_BOOTSTRAP="${DO_BOOTSTRAP:-no}"
  NO_CACHE="${NO_CACHE:-no}"
  if [ -z "${DO_PRUNE}" ]; then
    if [ "${SCOPE}" = "config" ]; then DO_PRUNE="no"; else DO_PRUNE="yes"; fi
  fi
}

scope_description() {
  case "${SCOPE}" in
    all)      echo "Everything (api, admin, patient, practitioner, gateway)" ;;
    backend)  echo "Backend & Admin only (api, celery, scheduler, admin)" ;;
    frontend) echo "Web apps only (patient, practitioner)" ;;
    config)   echo "Gateway & Portal landing page only (no image build)" ;;
  esac
}

confirm_plan() {
  header "Deployment Plan"
  if [ "${SKIP_PULL}" = "yes" ]; then
    echo "  Git pull       : Skipped (--skip-pull)"
  else
    echo "  Repository     : ${REPO_INPUT}"
    echo "  Branch         : ${BRANCH}"
  fi
  echo "  Update scope   : $(scope_description)"
  echo "  Pre-DB backup  : ${DO_BACKUP}"
  echo "  Run migrations : ${DO_MIGRATE}"
  echo "  First-time init: ${DO_BOOTSTRAP}"
  echo "  Clean no-cache : ${NO_CACHE}"
  echo "  Prune old imgs : ${DO_PRUNE}"
  echo ""

  if [ "${AUTO_YES}" != "yes" ] && [ -t 0 ]; then
    local proceed
    proceed="$(ask_yes_no "Proceed with this deployment?" "yes")"
    if [ "${proceed}" != "yes" ]; then
      info "Deployment cancelled by user. No changes were made."
      exit 0
    fi
  fi
}

backup_database() {
  if [ "${DO_BACKUP}" != "yes" ]; then
    return 0
  fi
  if ! db_is_running; then
    warn "Database container is not currently running; skipping pre-update backup."
    return 0
  fi

  header "Backing up PostgreSQL database"
  local ts db_user db_name out_file
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  db_user="${DATABASE_USER:-hcw}"
  db_name="${DATABASE_NAME:-hcw}"
  out_file="${REPO_DIR}/data/backups/sukoon_predeploy_${ts}.sql.gz"

  "${DC[@]}" exec -T db pg_dump -U "${db_user}" -d "${db_name}" | gzip -9 > "${out_file}"
  find "${REPO_DIR}/data/backups" -type f -name 'sukoon_*.sql.gz' -mtime +7 -delete || true
  success "Backup saved to ${out_file}"
}

pull_code() {
  if [ "${SKIP_PULL}" = "yes" ]; then
    info "Skipping git pull (--skip-pull)."
    return 0
  fi

  header "Pulling latest code"
  local dirty
  dirty="$(git status --porcelain --untracked-files=no)"
  if [ -n "${dirty}" ]; then
    error "Tracked files have local uncommitted modifications on this VM:"
    printf "%s\n" "${dirty}"
    error "Commit, stash, or discard local changes before pulling, or re-run with --skip-pull."
    exit 1
  fi

  local before_sha after_sha
  before_sha="$(git rev-parse --short HEAD)"

  info "Fetching '${BRANCH}' from '${REPO_INPUT}'..."
  git fetch "${REPO_INPUT}" "${BRANCH}"

  local current_branch
  current_branch="$(git symbolic-ref --short HEAD 2>/dev/null || echo "")"
  if [ "${current_branch}" != "${BRANCH}" ]; then
    if git show-ref --verify --quiet "refs/heads/${BRANCH}"; then
      git checkout "${BRANCH}"
    else
      git checkout -b "${BRANCH}" FETCH_HEAD
    fi
  fi

  if ! git merge --ff-only FETCH_HEAD; then
    if [ "${AUTO_YES}" != "yes" ] && [ -t 0 ]; then
      warn "Local branch '${BRANCH}' diverged from '${REPO_INPUT}/${BRANCH}'."
      local do_reset
      do_reset="$(ask_yes_no "Reset local branch cleanly to remote FETCH_HEAD?" "yes")"
      if [ "${do_reset}" = "yes" ]; then
        git reset --hard FETCH_HEAD
      else
        error "Aborted due to diverged git history."
        exit 1
      fi
    else
      error "Cannot fast-forward '${BRANCH}'. Re-run interactively or run 'git reset --hard FETCH_HEAD' first."
      exit 1
    fi
  fi
  after_sha="$(git rev-parse --short HEAD)"

  if [ "${before_sha}" = "${after_sha}" ]; then
    success "Already up to date at commit ${after_sha}."
  else
    success "Updated from ${before_sha} to ${after_sha}:"
    git log --oneline "${before_sha}..${after_sha}"
  fi
}

build_services() {
  if [ "${SCOPE}" = "config" ]; then
    info "Skipping Docker image builds (config/portal scope)."
    return 0
  fi

  local build_flags=()
  [ "${NO_CACHE}" = "yes" ] && build_flags+=(--no-cache)

  # Build backend (api + admin share the same builder stage), then each SPA one at
  # a time so a smaller VM does not run two heavy Node/Angular builds in parallel.
  case "${SCOPE}" in
    all)
      header "Building Backend & Admin images (api, admin)"
      "${DC[@]}" build "${build_flags[@]}" api admin
      header "Building Student web app (patient)"
      "${DC[@]}" build "${build_flags[@]}" patient
      header "Building Counsellor web app (practitioner)"
      "${DC[@]}" build "${build_flags[@]}" practitioner
      ;;
    backend)
      header "Building Backend & Admin images (api, admin)"
      "${DC[@]}" build "${build_flags[@]}" api admin
      ;;
    frontend)
      header "Building Student web app (patient)"
      "${DC[@]}" build "${build_flags[@]}" patient
      header "Building Counsellor web app (practitioner)"
      "${DC[@]}" build "${build_flags[@]}" practitioner
      ;;
  esac

  success "Docker image builds completed."
}

ensure_infra() {
  header "Ensuring database and Redis are healthy"
  "${DC[@]}" up -d db redis

  local tries=0
  while [ "${tries}" -lt 30 ]; do
    local db_ok redis_ok
    db_ok="$("${DOCKER_CMD[@]}" inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "$("${DC[@]}" ps -q db)" 2>/dev/null || echo "starting")"
    redis_ok="$("${DOCKER_CMD[@]}" inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "$("${DC[@]}" ps -q redis)" 2>/dev/null || echo "starting")"
    if [ "${db_ok}" = "healthy" ] && [ "${redis_ok}" = "healthy" ]; then
      success "Database and Redis are healthy."
      return 0
    fi
    tries=$((tries + 1))
    sleep 2
  done

  error "Timed out waiting for PostgreSQL / Redis to become healthy."
  exit 1
}

run_migrations() {
  if [ "${DO_MIGRATE}" != "yes" ] && [ "${DO_BOOTSTRAP}" != "yes" ]; then
    return 0
  fi

  ensure_infra

  if [ "${DO_MIGRATE}" = "yes" ]; then
    header "Applying database migrations"
    "${DC[@]}" run --rm --no-deps migrate < /dev/null
    success "Database migrations finished."
  fi

  if [ "${DO_BOOTSTRAP}" = "yes" ]; then
    header "Running first-time tenant provisioning"
    "${DC[@]}" run --rm --no-deps provision < /dev/null
    success "Tenant bootstrap finished."
  fi
}

launch_services() {
  header "Launching services"

  case "${SCOPE}" in
    all)
      ensure_infra
      "${DC[@]}" up -d --no-build --force-recreate \
        db redis livekit api admin celery scheduler patient practitioner gateway
      ;;
    backend)
      ensure_infra
      "${DC[@]}" up -d --no-build --force-recreate \
        api celery scheduler admin livekit gateway
      ;;
    frontend)
      "${DC[@]}" up -d --no-build --force-recreate \
        patient practitioner gateway
      ;;
    config)
      "${DC[@]}" up -d --no-build --force-recreate --no-deps gateway
      ;;
  esac

  success "Containers started."
}

wait_for_api() {
  local api_id=""
  local tries=0

  api_id="$("${DC[@]}" ps -q api 2>/dev/null || true)"
  if [ -n "${api_id}" ]; then
    info "Waiting for API container to pass health check..."
    while [ "${tries}" -lt 45 ]; do
      local status
      status="$("${DOCKER_CMD[@]}" inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${api_id}" 2>/dev/null || echo "starting")"
      if [ "${status}" = "healthy" ]; then
        return 0
      fi
      tries=$((tries + 1))
      sleep 2
    done
    warn "API container did not report healthy within timeout."
  fi
}

sync_runtime() {
  if [ "${SCOPE}" != "all" ] && [ "${SCOPE}" != "backend" ]; then
    return 0
  fi

  wait_for_api
  header "Syncing LiveKit, URLs, and Sukoon data in database"
  "${DC[@]}" exec -T api python manage.py sync_sukoon < /dev/null
  success "Runtime sync completed."
}

verify_deployment() {
  header "Verifying service health"
  local port="${GATEWAY_PORT:-8090}"

  wait_for_api
  "${DC[@]}" ps

  if command -v curl >/dev/null 2>&1; then
    echo ""
    info "Checking local HTTP endpoints on http://127.0.0.1:${port} ..."
    local paths=("/" "/en/admin/login/" "/student/" "/counsellor/" "/api/health/")
    local failed=0
    for p in "${paths[@]}"; do
      local code
      code="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}${p}" || echo "000")"
      if [[ "${code}" =~ ^(200|301|302)$ ]]; then
        printf "  %s%-20s -> HTTP %s%s\n" "${C_GREEN}" "${p}" "${code}" "${C_RESET}"
      else
        printf "  %s%-20s -> HTTP %s%s\n" "${C_RED}" "${p}" "${code}" "${C_RESET}"
        failed=1
      fi
    done

    if [ "${failed}" -eq 1 ]; then
      warn "One or more HTTP checks did not return 2xx/3xx yet. Check logs with:"
      echo "  ${DC[*]} logs --tail=50 api gateway"
    else
      success "All gateway endpoints responded cleanly."
    fi

    local lk_port="${LIVEKIT_PORT:-7880}"
    local lk_code
    lk_code="$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${lk_port}/" || echo "000")"
    if [ "${lk_code}" = "200" ]; then
      printf "  %s%-20s -> HTTP %s%s\n" "${C_GREEN}" "livekit:${lk_port}" "${lk_code}" "${C_RESET}"
    else
      printf "  %s%-20s -> HTTP %s%s\n" "${C_YELLOW}" "livekit:${lk_port}" "${lk_code}" "${C_RESET}"
    fi
  fi
}

cleanup_images() {
  if [ "${DO_PRUNE}" != "yes" ]; then
    return 0
  fi

  header "Cleaning up unused Docker images"
  "${DOCKER_CMD[@]}" image prune -f
  local avail_kb avail_gb
  avail_kb="$(df -Pk "${REPO_DIR}" | awk 'NR==2 {print $4}')"
  avail_gb="$(( avail_kb / 1024 / 1024 ))"
  success "Cleanup complete (${avail_gb} GB free on disk)."
}

main() {
  parse_args "$@"
  preflight
  prompt_options
  confirm_plan
  backup_database
  pull_code
  build_services
  run_migrations
  launch_services
  sync_runtime
  verify_deployment
  cleanup_images

  header "Deployment Finished"
  echo "Site URL    : https://${TENANT_PRIMARY_DOMAIN:-sukoon.campus-nexus.online}"
  echo "View logs   : ${DC[*]} logs -f --tail=50 api gateway"
  echo "Host Nginx  : If deploy/nginx/host-sukoon.conf changed, run:"
  echo "              sudo nginx -t && sudo systemctl reload nginx"
}

main "$@"

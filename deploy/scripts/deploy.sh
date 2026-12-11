#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Sukoon @ NITSRI - All-in-One Ubuntu VM Bootstrap & Deployment Script
#
# Designed to run directly after cloning the repository to ~/ on a fresh
# Ubuntu VM (no pre-installed Docker, Nginx, Certbot, curl, openssl, or .env
# required), as well as for repeat updates.
#
# Run interactively with no arguments:
#   ./deploy/scripts/deploy.sh
#
# Or run non-interactively using flags (see --help).
# ==============================================================================

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

DEFAULT_REMOTE_URL="https://github.com/Abdus-Samad-Saiyed/sukoon-nitsri.git"
DEFAULT_BRANCH="nit-srinagar"

REPO_INPUT=""
BRANCH=""
SCOPE=""            # all | backend | frontend | config
DO_BACKUP=""        # yes | no
DO_MIGRATE=""       # yes | no
DO_BOOTSTRAP=""     # yes | no
DO_SEED_DEMO=""     # yes | no
NO_CACHE=""         # yes | no
DO_PRUNE=""         # yes | no
DO_SETUP_VM=""      # yes | no
DO_HOST_NGINX=""    # yes | no
DO_TLS=""           # yes | no
DO_FIREWALL=""      # yes | no
CLI_DOMAIN=""
CLI_LIVEKIT_DOMAIN=""
CLI_ADMIN_EMAIL=""
RECONFIGURE="no"
ENV_DOMAIN_CHANGED="no"
SKIP_PULL="no"
AUTO_YES="no"
IS_FRESH_DB="no"
GENERATED_ADMIN_PW=""
DEMO_ACCOUNT_PW=""

DC=(docker compose)
DOCKER_CMD=(docker)
SUDO_CMD=""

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
Sukoon @ NITSRI - Ubuntu VM Bootstrap & Deployment Helper

Usage:
  ./deploy/scripts/deploy.sh [options]

Works on both a brand-new Ubuntu VM (cloned straight into ~/) and existing
deployments. Installs missing OS tools & Docker, generates all secrets/hashes/
keys in .env, configures host Nginx + TLS + firewall, builds containers, runs
migrations & tenant provisioning, and verifies health checks.

Options:
  --repo <url|remote>   Git repository URL or remote name to pull from
                        (default: current 'origin' remote)
  --branch <name>       Branch to pull and deploy (default: current branch)
  --skip-pull           Skip git pull and deploy the code already on disk
  --reconfigure         Re-prompt for domain, LiveKit, admin email, and SMTP
  --domain <host>       Set primary domain or IP non-interactively (implies --reconfigure)
  --livekit-domain <h>  Set LiveKit subdomain (default: lk.<domain>)
  --admin-email <email> Set initial/superuser email address
  --setup-vm            Install missing OS packages/Docker & configure Nginx/UFW
  --no-setup-vm         Skip OS package installation and host Nginx/TLS/UFW setup
  --tls                 Attempt Let's Encrypt HTTPS certificate setup via Certbot
  --no-tls              Skip Certbot HTTPS setup
  --scope <name>        What to rebuild:
                          all       Everything (Backend, Admin, Student, Counsellor)
                          backend   Backend API, Celery & Django Admin only
                          frontend  Student & Counsellor web apps only
                          config    Gateway Nginx & portal landing page only (instant)
  --backup              Create pre-deployment PostgreSQL backup
  --no-backup           Skip pre-deployment PostgreSQL backup
  --migrate             Run Django database migrations before starting app
  --no-migrate          Skip Django database migrations
  --bootstrap           Run first-time tenant setup (auto-enabled on fresh DB)
  --seed-demo           Seed starter NITSRI counsellors & student demo accounts
  --no-seed-demo        Do not seed demo counsellor/student accounts
  --no-cache            Clean rebuild without Docker layer cache (slower)
  --prune               Remove old unused Docker images after deploy
  --no-prune            Keep old Docker images after deploy
  -y, --yes             Run non-interactively using defaults + provided flags
  -h, --help            Show this help text and exit

Examples:
  # Fresh Ubuntu VM: clone repo to ~/ and run guided setup
  git clone https://github.com/Abdus-Samad-Saiyed/sukoon-nitsri.git ~/sukoon-nitsri
  cd ~/sukoon-nitsri && ./deploy/scripts/deploy.sh

  # Unattended full setup/update
  ./deploy/scripts/deploy.sh -y --setup-vm --scope all
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)        REPO_INPUT="${2:?--repo requires a value}"; shift 2 ;;
      --branch)      BRANCH="${2:?--branch requires a value}"; shift 2 ;;
      --skip-pull)   SKIP_PULL="yes"; shift ;;
      --reconfigure)      RECONFIGURE="yes"; shift ;;
      --domain)           CLI_DOMAIN="${2:?--domain requires a value}"; RECONFIGURE="yes"; shift 2 ;;
      --livekit-domain)   CLI_LIVEKIT_DOMAIN="${2:?--livekit-domain requires a value}"; RECONFIGURE="yes"; shift 2 ;;
      --admin-email)      CLI_ADMIN_EMAIL="${2:?--admin-email requires a value}"; RECONFIGURE="yes"; shift 2 ;;
      --setup-vm)         DO_SETUP_VM="yes"; shift ;;
      --no-setup-vm) DO_SETUP_VM="no"; DO_HOST_NGINX="no"; DO_TLS="no"; DO_FIREWALL="no"; shift ;;
      --tls)         DO_TLS="yes"; shift ;;
      --no-tls)      DO_TLS="no"; shift ;;
      --scope)       SCOPE="${2:?--scope requires a value}"; shift 2 ;;
      --no-backup)   DO_BACKUP="no"; shift ;;
      --backup)      DO_BACKUP="yes"; shift ;;
      --migrate)     DO_MIGRATE="yes"; shift ;;
      --no-migrate)  DO_MIGRATE="no"; shift ;;
      --bootstrap)   DO_BOOTSTRAP="yes"; shift ;;
      --seed-demo)   DO_SEED_DEMO="yes"; shift ;;
      --no-seed-demo) DO_SEED_DEMO="no"; shift ;;
      --no-cache)    NO_CACHE="yes"; shift ;;
      --prune)       DO_PRUNE="yes"; shift ;;
      --no-prune)    DO_PRUNE="no"; shift ;;
      -y|--yes)      AUTO_YES="yes"; shift ;;
      -h|--help)     usage; exit 0 ;;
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

ask_secret() {
  local prompt="$1"
  local hint="$2"
  local reply=""
  printf "%s%s%s [%s]: " "${C_BOLD}" "${prompt}" "${C_RESET}" "${hint}" >&2
  read -r -s reply
  printf "\n" >&2
  printf "%s" "${reply}"
}

ask_yes_no() {
  local prompt="$1"
  local default="$2"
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

init_privilege() {
  if [ "$(id -u)" -eq 0 ]; then
    SUDO_CMD=""
  elif command -v sudo >/dev/null 2>&1; then
    SUDO_CMD="sudo"
  else
    error "This script requires root or sudo privileges to configure system packages and Docker."
    exit 1
  fi
}

run_root() {
  if [ -n "${SUDO_CMD}" ]; then
    sudo "$@"
  else
    "$@"
  fi
}

run_git() {
  git -c safe.directory="${REPO_DIR}" "$@"
}

is_ubuntu_or_debian() {
  [ -r /etc/os-release ] && grep -qiE '^(ID|ID_LIKE)=.*(ubuntu|debian)' /etc/os-release
}

wait_for_apt_locks() {
  local waited=0
  local lock
  while [ "${waited}" -lt 120 ]; do
    local busy="no"
    for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
      if [ -e "${lock}" ] && command -v fuser >/dev/null 2>&1 && run_root fuser "${lock}" >/dev/null 2>&1; then
        busy="yes"
        break
      fi
    done
    [ "${busy}" = "no" ] && return 0
    if [ "${waited}" -eq 0 ]; then
      info "Waiting for background apt/dpkg lock (e.g. unattended-upgrades) to clear..."
    fi
    sleep 3
    waited=$(( waited + 3 ))
  done
}

apt_install() {
  wait_for_apt_locks
  run_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  wait_for_apt_locks
  run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
}

is_ipv4_or_local() {
  local host="$1"
  [[ "${host}" == "localhost" ]] || [[ "${host}" == "127.0.0.1" ]] || [[ "${host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

detect_public_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip="$(curl -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [ -z "${ip}" ] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  printf "%s" "${ip:-127.0.0.1}"
}

ensure_ubuntu_prereqs() {
  if ! is_ubuntu_or_debian; then
    warn "Non-Ubuntu/Debian OS detected; skipping automatic apt package installation."
    return 0
  fi

  local missing_pkgs=()
  command -v curl >/dev/null 2>&1 || missing_pkgs+=(curl)
  command -v openssl >/dev/null 2>&1 || missing_pkgs+=(openssl)
  command -v gpg >/dev/null 2>&1 || missing_pkgs+=(gnupg)
  [ -d /etc/ssl/certs ] || missing_pkgs+=(ca-certificates)
  if [ "${SKIP_PULL}" != "yes" ] && ! command -v git >/dev/null 2>&1; then
    missing_pkgs+=(git)
  fi
  if [ "${DO_HOST_NGINX:-yes}" != "no" ]; then
    command -v nginx >/dev/null 2>&1 || missing_pkgs+=(nginx)
    command -v certbot >/dev/null 2>&1 || missing_pkgs+=(certbot python3-certbot-nginx)
  fi
  if [ "${DO_FIREWALL:-yes}" != "no" ]; then
    command -v ufw >/dev/null 2>&1 || missing_pkgs+=(ufw)
  fi

  if [ "${#missing_pkgs[@]}" -gt 0 ]; then
    if [ "${DO_SETUP_VM}" = "no" ]; then
      warn "Missing system packages (${missing_pkgs[*]}); skipped due to --no-setup-vm."
    elif [ "${AUTO_YES}" = "yes" ] || [ "${DO_SETUP_VM}" = "yes" ] || [ ! -t 0 ] ||
        [ "$(ask_yes_no "Install missing Ubuntu packages (${missing_pkgs[*]})?" "yes")" = "yes" ]; then
      header "Installing missing Ubuntu prerequisites"
      apt_install ca-certificates "${missing_pkgs[@]}"
      success "Installed required Ubuntu packages."
    fi
  fi
}

install_docker_ubuntu() {
  if ! is_ubuntu_or_debian; then
    error "Docker Engine & Compose v2 are required. Install them from https://docs.docker.com/engine/install/."
    exit 1
  fi

  header "Installing Docker Engine & Compose plugin (Ubuntu)"
  apt_install ca-certificates curl gnupg lsb-release

  . /etc/os-release
  local distro_id="${ID:-ubuntu}"
  local codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
  if [ -z "${codename}" ] && command -v lsb_release >/dev/null 2>&1; then
    codename="$(lsb_release -cs)"
  fi
  if [ "${distro_id}" != "debian" ]; then
    distro_id="ubuntu"
  fi

  run_root install -m 0755 -d /etc/apt/keyrings
  run_root curl -fsSL "https://download.docker.com/linux/${distro_id}/gpg" -o /etc/apt/keyrings/docker.asc
  run_root chmod a+r /etc/apt/keyrings/docker.asc

  local arch
  arch="$(dpkg --print-architecture)"
  printf "deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n" \
    "${arch}" "${distro_id}" "${codename}" | run_root tee /etc/apt/sources.list.d/docker.list >/dev/null

  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  configure_docker_daemon
  success "Docker Engine and Compose plugin installed."
}

configure_docker_daemon() {
  if [ ! -f /etc/docker/daemon.json ]; then
    run_root install -m 0755 -d /etc/docker
    cat <<'EOF' | run_root tee /etc/docker/daemon.json >/dev/null
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
    info "Configured Docker daemon log rotation in /etc/docker/daemon.json."
  fi

  if command -v systemctl >/dev/null 2>&1; then
    run_root systemctl enable --now docker >/dev/null 2>&1 || run_root systemctl start docker
  fi

  local target_user="${SUDO_USER:-${USER:-}}"
  if [ -n "${target_user}" ] && [ "${target_user}" != "root" ] && getent group docker >/dev/null 2>&1; then
    if ! id -nG "${target_user}" 2>/dev/null | grep -qw docker; then
      run_root usermod -aG docker "${target_user}" || true
      info "Added '${target_user}' to the 'docker' group (takes effect on next login; using sudo for this run)."
    fi
  fi
}

detect_docker() {
  local needs_docker="no"
  if ! command -v docker >/dev/null 2>&1; then
    needs_docker="yes"
  elif ! docker compose version >/dev/null 2>&1 && ! run_root docker compose version >/dev/null 2>&1; then
    needs_docker="yes"
  fi

  if [ "${needs_docker}" = "yes" ]; then
    if [ "${DO_SETUP_VM}" = "no" ]; then
      error "Docker Engine & Compose v2 are required. Re-run without --no-setup-vm."
      exit 1
    elif [ "${AUTO_YES}" = "yes" ] || [ "${DO_SETUP_VM}" = "yes" ] || [ ! -t 0 ] ||
        [ "$(ask_yes_no "Docker Engine / Compose plugin is not installed. Install official Docker packages now?" "yes")" = "yes" ]; then
      install_docker_ubuntu
    else
      error "Docker is required to run Sukoon. Aborting."
      exit 1
    fi
  else
    configure_docker_daemon
  fi

  if docker info >/dev/null 2>&1; then
    DC=(docker compose)
    DOCKER_CMD=(docker)
  elif [ -n "${SUDO_CMD}" ] && sudo docker info >/dev/null 2>&1; then
    DC=(sudo docker compose)
    DOCKER_CMD=(sudo docker)
    info "Using 'sudo' for Docker commands."
  else
    error "Cannot access the Docker daemon. Check 'sudo systemctl status docker'."
    exit 1
  fi

  if ! "${DC[@]}" up --help | grep -F -- " --wait" >/dev/null; then
    error "Docker Compose with 'up --wait' is required. Install/upgrade docker-compose-plugin."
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

rand_password() {
  local bytes="${1:-18}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 "${bytes}" | tr -dc 'A-Za-z0-9' | head -c 24
  else
    rand_hex 12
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

detect_fresh_db() {
  local pg_dir="${REPO_DIR}/data/postgres_data"
  IS_FRESH_DB="yes"
  if [ -d "${pg_dir}" ]; then
    if [ ! -r "${pg_dir}" ] || [ -n "$(ls -A "${pg_dir}" 2>/dev/null || true)" ]; then
      IS_FRESH_DB="no"
    fi
  fi
}

ensure_env_config() {
  local env_file="${REPO_DIR}/.env"
  local had_env="yes"
  [ -f "${env_file}" ] || had_env="no"

  if [ "${had_env}" = "no" ]; then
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

  # First-run or --reconfigure interactive domain/admin/SMTP setup
  if [ "${had_env}" = "no" ] || [ "${RECONFIGURE}" = "yes" ]; then
    [ "${RECONFIGURE}" = "yes" ] && ENV_DOMAIN_CHANGED="yes"
    local detected_ip default_domain domain_input lk_host admin_email_input admin_pw_input use_nginx
    detected_ip="$(detect_public_ip)"
    default_domain="${CLI_DOMAIN:-${TENANT_PRIMARY_DOMAIN:-}}"
    if [ -z "${default_domain}" ] || [ "${default_domain}" = "sukoon.campus-nexus.online" ]; then
      default_domain="${detected_ip}"
    fi

    if [ -n "${CLI_DOMAIN}" ]; then
      domain_input="${CLI_DOMAIN}"
      if is_ipv4_or_local "${domain_input}"; then
        DO_HOST_NGINX="${DO_HOST_NGINX:-yes}"
        DO_TLS="no"
        if [ "${DO_HOST_NGINX}" = "yes" ]; then
          set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"
          set_env_var "${env_file}" "GATEWAY_PORT" "8090"
          set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "http://${domain_input}/counsellor"
          set_env_var "${env_file}" "PATIENT_BASE_URL" "http://${domain_input}/student"
          set_env_var "${env_file}" "BACKEND_BASE_URL" "http://${domain_input}"
          set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "http://${domain_input}"
        else
          set_env_var "${env_file}" "GATEWAY_BIND" "0.0.0.0"
          set_env_var "${env_file}" "GATEWAY_PORT" "8090"
          set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "http://${domain_input}:8090/counsellor"
          set_env_var "${env_file}" "PATIENT_BASE_URL" "http://${domain_input}:8090/student"
          set_env_var "${env_file}" "BACKEND_BASE_URL" "http://${domain_input}:8090"
          set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "http://${domain_input}:8090"
        fi
        set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain_input}"
        set_env_var "${env_file}" "LIVEKIT_URL" "http://${domain_input}:7880"
        set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain_input},localhost,127.0.0.1"
      else
        lk_host="${CLI_LIVEKIT_DOMAIN:-lk.${domain_input}}"
        DO_HOST_NGINX="${DO_HOST_NGINX:-yes}"
        set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain_input}"
        set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"
        set_env_var "${env_file}" "GATEWAY_PORT" "8090"
        set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "https://${domain_input}/counsellor"
        set_env_var "${env_file}" "PATIENT_BASE_URL" "https://${domain_input}/student"
        set_env_var "${env_file}" "BACKEND_BASE_URL" "https://${domain_input}"
        set_env_var "${env_file}" "LIVEKIT_URL" "https://${lk_host}"
        set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "https://${domain_input},http://${domain_input}"
        set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain_input},localhost,127.0.0.1"
      fi
      if [ -n "${CLI_ADMIN_EMAIL}" ]; then
        set_env_var "${env_file}" "SUPERUSER_EMAIL" "${CLI_ADMIN_EMAIL}"
      fi
      ENV_DOMAIN_CHANGED="yes"
      changed=1
    elif [ "${AUTO_YES}" != "yes" ] && [ -t 0 ]; then
      header "Initial Server & Domain Configuration"
      echo "${C_DIM}Enter a DNS domain (recommended for HTTPS + WebRTC calls, e.g. sukoon.campus-nexus.online)${C_RESET}"
      echo "${C_DIM}or use this VM's public IP (${detected_ip}) for HTTP-only testing.${C_RESET}"
      domain_input="$(ask_text "Primary domain or VM IP" "${default_domain}")"

      if is_ipv4_or_local "${domain_input}"; then
        use_nginx="$(ask_yes_no "Put host Nginx in front on port 80?" "yes")"
        if [ "${use_nginx}" = "yes" ]; then
          DO_HOST_NGINX="yes"
          DO_TLS="no"
          set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"
          set_env_var "${env_file}" "GATEWAY_PORT" "8090"
          set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "http://${domain_input}/counsellor"
          set_env_var "${env_file}" "PATIENT_BASE_URL" "http://${domain_input}/student"
          set_env_var "${env_file}" "BACKEND_BASE_URL" "http://${domain_input}"
          set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "http://${domain_input}"
        else
          DO_HOST_NGINX="no"
          DO_TLS="no"
          set_env_var "${env_file}" "GATEWAY_BIND" "0.0.0.0"
          set_env_var "${env_file}" "GATEWAY_PORT" "8090"
          set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "http://${domain_input}:8090/counsellor"
          set_env_var "${env_file}" "PATIENT_BASE_URL" "http://${domain_input}:8090/student"
          set_env_var "${env_file}" "BACKEND_BASE_URL" "http://${domain_input}:8090"
          set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "http://${domain_input}:8090"
        fi
        set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain_input}"
        set_env_var "${env_file}" "LIVEKIT_URL" "http://${domain_input}:7880"
        set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain_input},localhost,127.0.0.1"
      else
        lk_host="$(ask_text "LiveKit subdomain" "lk.${domain_input}")"
        DO_HOST_NGINX="${DO_HOST_NGINX:-yes}"
        set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain_input}"
        set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"
        set_env_var "${env_file}" "GATEWAY_PORT" "8090"
        set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "https://${domain_input}/counsellor"
        set_env_var "${env_file}" "PATIENT_BASE_URL" "https://${domain_input}/student"
        set_env_var "${env_file}" "BACKEND_BASE_URL" "https://${domain_input}"
        set_env_var "${env_file}" "LIVEKIT_URL" "https://${lk_host}"
        set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "https://${domain_input},http://${domain_input}"
        set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain_input},localhost,127.0.0.1"
      fi

      local default_admin_email="admin@nitsri.ac.in"
      if ! is_ipv4_or_local "${domain_input}"; then
        default_admin_email="admin@${domain_input}"
      fi
      admin_email_input="$(ask_text "Initial admin email" "${SUPERUSER_EMAIL:-${default_admin_email}}")"
      set_env_var "${env_file}" "SUPERUSER_EMAIL" "${admin_email_input}"

      admin_pw_input="$(ask_secret "Initial admin password" "leave blank to auto-generate strong password")"
      if [ -n "${admin_pw_input}" ]; then
        set_env_var "${env_file}" "SUPERUSER_PASSWORD" "${admin_pw_input}"
      fi

      if [ "$(ask_yes_no "Configure SMTP email credentials now (for verification codes & notifications)?" "no")" = "yes" ]; then
        set_env_var "${env_file}" "EMAIL_HOST" "$(ask_text "SMTP host" "${EMAIL_HOST:-smtp.gmail.com}")"
        set_env_var "${env_file}" "EMAIL_PORT" "$(ask_text "SMTP port" "${EMAIL_PORT:-587}")"
        set_env_var "${env_file}" "EMAIL_USE_TLS" "$(ask_text "Use STARTTLS (True/False)" "${EMAIL_USE_TLS:-True}")"
        set_env_var "${env_file}" "EMAIL_HOST_USER" "$(ask_text "SMTP username" "${EMAIL_HOST_USER:-}")"
        local smtp_pw
        smtp_pw="$(ask_secret "SMTP password" "hidden")"
        [ -n "${smtp_pw}" ] && set_env_var "${env_file}" "EMAIL_HOST_PASSWORD" "${smtp_pw}"
        set_env_var "${env_file}" "DEFAULT_FROM_EMAIL" "$(ask_text "From email address" "${DEFAULT_FROM_EMAIL:-noreply@${domain_input}}")"
      fi
      changed=1
    elif [ "${had_env}" = "no" ]; then
      # Non-interactive fresh VM: use detected IP if domain is still the example placeholder
      if [ -z "${TENANT_PRIMARY_DOMAIN:-}" ] || [ "${TENANT_PRIMARY_DOMAIN:-}" = "sukoon.campus-nexus.online" ]; then
        set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${detected_ip}"
        set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"
        set_env_var "${env_file}" "GATEWAY_PORT" "8090"
        set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "http://${detected_ip}/counsellor"
        set_env_var "${env_file}" "PATIENT_BASE_URL" "http://${detected_ip}/student"
        set_env_var "${env_file}" "BACKEND_BASE_URL" "http://${detected_ip}"
        set_env_var "${env_file}" "LIVEKIT_URL" "http://${detected_ip}:7880"
        set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "http://${detected_ip}"
        set_env_var "${env_file}" "ALLOWED_HOSTS" "${detected_ip},localhost,127.0.0.1"
        changed=1
      fi
    fi

    set -a
    # shellcheck disable=SC1091
    . "${env_file}"
    set +a
  fi

  # Core Django secret (64-char hex)
  if [ -z "${DJANGOSECRET_KEY:-}" ] || [ "${DJANGOSECRET_KEY:-}" = "changeme" ] || [[ "${DJANGOSECRET_KEY:-}" == changeme* ]]; then
    DJANGOSECRET_KEY="$(rand_hex 32)"
    set_env_var "${env_file}" "DJANGOSECRET_KEY" "${DJANGOSECRET_KEY}"
    info "Generated 64-char DJANGOSECRET_KEY in .env."
    changed=1
  fi

  # Attachment encryption-at-rest key (distinct 64-char hex; enable automatically on fresh DB)
  if [ -z "${BLOB_ENCRYPTION_KEY:-}" ] || [ "${#BLOB_ENCRYPTION_KEY}" -lt 32 ] || [ "${BLOB_ENCRYPTION_KEY:-}" = "${DJANGOSECRET_KEY}" ]; then
    BLOB_ENCRYPTION_KEY="$(rand_hex 32)"
    while [ "${BLOB_ENCRYPTION_KEY}" = "${DJANGOSECRET_KEY}" ]; do
      BLOB_ENCRYPTION_KEY="$(rand_hex 32)"
    done
    set_env_var "${env_file}" "BLOB_ENCRYPTION_KEY" "${BLOB_ENCRYPTION_KEY}"
    info "Generated 64-char BLOB_ENCRYPTION_KEY in .env."
    changed=1
  fi
  if [ -z "${BLOB_ENCRYPTION:-}" ]; then
    if [ "${IS_FRESH_DB}" = "yes" ]; then
      set_env_var "${env_file}" "BLOB_ENCRYPTION" "True"
      info "Enabled BLOB_ENCRYPTION=True for fresh deployment."
    else
      set_env_var "${env_file}" "BLOB_ENCRYPTION" "False"
    fi
    changed=1
  fi

  # LiveKit API key + 48-char secret
  if [ -z "${LIVEKIT_API_KEY:-}" ] || [ "${LIVEKIT_API_KEY:-}" = "devkey" ] || [ "${LIVEKIT_API_KEY:-}" = "sukoon_livekit" ] || [[ "${LIVEKIT_API_KEY:-}" == changeme* ]]; then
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

  # Database password + superuser credentials on fresh DB
  if [ "${IS_FRESH_DB}" = "yes" ]; then
    if [ -z "${DATABASE_PASSWORD:-}" ] || [ "${DATABASE_PASSWORD:-}" = "hcw" ]; then
      DATABASE_PASSWORD="$(rand_hex 16)"
      set_env_var "${env_file}" "DATABASE_PASSWORD" "${DATABASE_PASSWORD}"
      info "Generated random DATABASE_PASSWORD for new database."
      changed=1
    fi
    if [ -z "${SUPERUSER_EMAIL:-}" ]; then
      SUPERUSER_EMAIL="admin@nitsri.ac.in"
      set_env_var "${env_file}" "SUPERUSER_EMAIL" "${SUPERUSER_EMAIL}"
      changed=1
    fi
    if [ -z "${SUPERUSER_PASSWORD:-}" ] || [ "${SUPERUSER_PASSWORD:-}" = "admin" ] || [[ "${SUPERUSER_PASSWORD:-}" == changeme* ]]; then
      SUPERUSER_PASSWORD="$(rand_password 18)"
      GENERATED_ADMIN_PW="${SUPERUSER_PASSWORD}"
      set_env_var "${env_file}" "SUPERUSER_PASSWORD" "${SUPERUSER_PASSWORD}"
      info "Generated strong SUPERUSER_PASSWORD in .env."
      changed=1
    fi
  fi

  # Remaining Sukoon defaults
  local domain="${TENANT_PRIMARY_DOMAIN:-sukoon.campus-nexus.online}"
  if [ -z "${TENANT_SCHEMA:-}" ]; then set_env_var "${env_file}" "TENANT_SCHEMA" "sukoon"; changed=1; fi
  if [ -z "${TENANT_NAME:-}" ]; then set_env_var "${env_file}" "TENANT_NAME" "Sukoon @ NITSRI"; changed=1; fi
  if [ -z "${TENANT_PRIMARY_DOMAIN:-}" ]; then set_env_var "${env_file}" "TENANT_PRIMARY_DOMAIN" "${domain}"; changed=1; fi
  if [ -z "${SUKOON_ANONYMOUS_BOOKING:-}" ]; then set_env_var "${env_file}" "SUKOON_ANONYMOUS_BOOKING" "true"; changed=1; fi
  if [ -z "${PRACTITIONER_BASE_URL:-}" ] || [[ "${PRACTITIONER_BASE_URL:-}" == */practitioner ]]; then
    set_env_var "${env_file}" "PRACTITIONER_BASE_URL" "https://${domain}/counsellor"
    changed=1
  fi
  if [ -z "${PATIENT_BASE_URL:-}" ] || [[ "${PATIENT_BASE_URL:-}" == */patient ]]; then
    set_env_var "${env_file}" "PATIENT_BASE_URL" "https://${domain}/student"
    changed=1
  fi
  if [ -z "${LIVEKIT_URL:-}" ]; then set_env_var "${env_file}" "LIVEKIT_URL" "https://lk.${domain}"; changed=1; fi
  if [ -z "${LIVEKIT_INTERNAL_URL+x}" ]; then set_env_var "${env_file}" "LIVEKIT_INTERNAL_URL" "http://livekit:7880"; changed=1; fi
  if [ -z "${DEFAULT_TIME_ZONE:-}" ]; then set_env_var "${env_file}" "DEFAULT_TIME_ZONE" "Asia/Kolkata"; changed=1; fi
  if [ -z "${CSRF_TRUSTED_ORIGINS:-}" ]; then set_env_var "${env_file}" "CSRF_TRUSTED_ORIGINS" "https://${domain}"; changed=1; fi
  if [ -z "${ALLOWED_HOSTS:-}" ]; then set_env_var "${env_file}" "ALLOWED_HOSTS" "${domain},localhost,127.0.0.1"; changed=1; fi
  if [ -z "${DEBUG:-}" ]; then set_env_var "${env_file}" "DEBUG" "False"; changed=1; fi
  if [ -z "${GATEWAY_PORT:-}" ]; then set_env_var "${env_file}" "GATEWAY_PORT" "8090"; changed=1; fi
  if [ -z "${GATEWAY_BIND:-}" ]; then set_env_var "${env_file}" "GATEWAY_BIND" "127.0.0.1"; changed=1; fi
  if [ -z "${WEBPUSH_VAPID_CLAIMS_EMAIL:-}" ]; then
    local claims_email="${SUPERUSER_EMAIL:-admin@nitsri.ac.in}"
    set_env_var "${env_file}" "WEBPUSH_VAPID_CLAIMS_EMAIL" "mailto:${claims_email}"
    changed=1
  fi

  chmod 600 "${env_file}"

  if [ "${changed}" -eq 1 ]; then
    set -a
    # shellcheck disable=SC1091
    . "${env_file}"
    set +a
    success "Saved Sukoon secrets and configuration to ${env_file}."
  fi
}

ensure_vapid_keys() {
  local env_file="${REPO_DIR}/.env"
  if [ -n "${WEBPUSH_VAPID_PUBLIC_KEY:-}" ] && [ -n "${WEBPUSH_VAPID_PRIVATE_KEY:-}" ]; then
    return 0
  fi

  # Requires the api image to already be built
  if ! "${DOCKER_CMD[@]}" image inspect "docker.io/iabsis/hcw6-backend:${TAG:-latest}" >/dev/null 2>&1; then
    warn "Backend image not built yet; skipping automatic VAPID key generation."
    return 0
  fi

  header "Generating Web Push VAPID keypair"
  local vapid_out pub priv
  vapid_out="$("${DC[@]}" run --rm --no-deps -T --entrypoint python api -c "
import base64
from py_vapid import Vapid
from cryptography.hazmat.primitives import serialization
v = Vapid()
v.generate_keys()
priv = base64.urlsafe_b64encode(v.private_key.private_numbers().private_value.to_bytes(32, 'big')).rstrip(b'=').decode()
pub = base64.urlsafe_b64encode(v.public_key.public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)).rstrip(b'=').decode()
print(pub)
print(priv)
" < /dev/null)"

  pub="$(printf "%s\n" "${vapid_out}" | sed -n '1p' | tr -d '\r')"
  priv="$(printf "%s\n" "${vapid_out}" | sed -n '2p' | tr -d '\r')"

  if [ -n "${pub}" ] && [ -n "${priv}" ]; then
    set_env_var "${env_file}" "WEBPUSH_VAPID_PUBLIC_KEY" "${pub}"
    set_env_var "${env_file}" "WEBPUSH_VAPID_PRIVATE_KEY" "${priv}"
    set -a
    # shellcheck disable=SC1091
    . "${env_file}"
    set +a
    success "Generated EC P-256 Web Push VAPID keys in ${env_file}."
  else
    warn "Could not generate VAPID keys automatically."
  fi
}

preflight() {
  header "Checking Ubuntu VM environment"
  cd "${REPO_DIR}"
  init_privilege
  detect_fresh_db
  ensure_ubuntu_prereqs
  detect_docker

  if [ "${SKIP_PULL}" != "yes" ] && ! command -v git >/dev/null 2>&1; then
    error "Git is required for pulling deployment source. Install git or pass --skip-pull."
    exit 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    error "curl is required for health checks."
    exit 1
  fi

  local current_remote current_branch
  current_remote="$(run_git remote get-url origin 2>/dev/null || echo "${DEFAULT_REMOTE_URL}")"
  current_branch="$(run_git symbolic-ref --short HEAD 2>/dev/null || echo "${DEFAULT_BRANCH}")"

  DEFAULT_REMOTE_URL="${current_remote}"
  DEFAULT_BRANCH="${current_branch}"

  ensure_env_config
  "${DC[@]}" config --quiet

  mkdir -p "${REPO_DIR}/data/uploads" "${REPO_DIR}/data/backups"
  if [ "$(stat -c '%u' "${REPO_DIR}/data/uploads" 2>/dev/null || echo 1000)" != "1000" ]; then
    info "Setting uploads directory ownership for container user (uid 1000)..."
    run_root chown -R 1000:1000 "${REPO_DIR}/data/uploads"
  fi

  local avail_kb avail_gb
  avail_kb="$(df -Pk "${REPO_DIR}" | awk 'NR==2 {print $4}')"
  avail_gb="$(( avail_kb / 1024 / 1024 ))"
  info "Repository folder : ${REPO_DIR}"
  info "Database state    : $([ "${IS_FRESH_DB}" = "yes" ] && echo "Fresh / empty (will bootstrap)" || echo "Existing volume")"
  info "Free disk space   : ${avail_gb} GB available"
  if [ "${avail_gb}" -lt 4 ]; then
    warn "Low disk space (${avail_gb} GB free). Docker builds may fail if disk fills up."
  fi
}

db_is_running() {
  "${DC[@]}" ps --status running --services 2>/dev/null | grep -qx "db"
}

prompt_options() {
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
      if [ "${SCOPE}" = "all" ] || [ "${SCOPE}" = "backend" ] || [ "${IS_FRESH_DB}" = "yes" ]; then
        DO_MIGRATE="$(ask_yes_no "Run database schema migrations after building?" "yes")"
      else
        DO_MIGRATE="$(ask_yes_no "Run database schema migrations?" "no")"
      fi
    fi

    if [ -z "${DO_BOOTSTRAP}" ]; then
      DO_BOOTSTRAP="$(ask_yes_no "Run first-time tenant provisioning?" "${IS_FRESH_DB}")"
    fi

    if [ -z "${DO_SEED_DEMO}" ] && ( [ "${SCOPE}" = "all" ] || [ "${SCOPE}" = "backend" ] || [ "${DO_BOOTSTRAP}" = "yes" ] ); then
      DO_SEED_DEMO="$(ask_yes_no "Seed starter NITSRI counsellor & student accounts (ananya/aarav/kavita/student1)?" "${IS_FRESH_DB}")"
    fi

    if [ -z "${DO_HOST_NGINX}" ] && [ "${DO_SETUP_VM}" != "no" ] && is_ubuntu_or_debian; then
      DO_HOST_NGINX="$(ask_yes_no "Configure host Nginx reverse proxy (/etc/nginx/sites-available/sukoon)?" "yes")"
    fi

    if [ -z "${DO_TLS}" ] && [ "${DO_HOST_NGINX:-no}" = "yes" ] && ! is_ipv4_or_local "${TENANT_PRIMARY_DOMAIN:-localhost}"; then
      DO_TLS="$(ask_yes_no "Provision/check HTTPS TLS certificate with Certbot?" "yes")"
    fi

    if [ -z "${DO_FIREWALL}" ] && [ "${DO_SETUP_VM}" != "no" ] && is_ubuntu_or_debian; then
      DO_FIREWALL="$(ask_yes_no "Configure UFW firewall rules (SSH, HTTP/HTTPS, LiveKit WebRTC ports)?" "yes")"
    fi

    if [ -z "${NO_CACHE}" ] && [ "${SCOPE}" != "config" ]; then
      NO_CACHE="$(ask_yes_no "Clean rebuild without Docker cache? (Slower; only if builds look stale)" "no")"
    fi

    if [ -z "${DO_PRUNE}" ] && [ "${SCOPE}" != "config" ]; then
      DO_PRUNE="$(ask_yes_no "Clean up unused old Docker images afterward to save disk space?" "yes")"
    fi
  fi

  REPO_INPUT="${REPO_INPUT:-${DEFAULT_REMOTE_URL}}"
  BRANCH="${BRANCH:-${DEFAULT_BRANCH}}"
  SCOPE="${SCOPE:-all}"
  if [ -z "${DO_BACKUP}" ]; then
    if db_is_running; then DO_BACKUP="yes"; else DO_BACKUP="no"; fi
  fi
  if [ -z "${DO_MIGRATE}" ]; then
    if [ "${SCOPE}" = "all" ] || [ "${SCOPE}" = "backend" ] || [ "${IS_FRESH_DB}" = "yes" ]; then
      DO_MIGRATE="yes"
    else
      DO_MIGRATE="no"
    fi
  fi
  DO_BOOTSTRAP="${DO_BOOTSTRAP:-${IS_FRESH_DB}}"
  DO_SEED_DEMO="${DO_SEED_DEMO:-no}"
  if [ "${DO_SEED_DEMO}" = "yes" ]; then
    if [ -n "${SUKOON_DEMO_PASSWORD:-}" ]; then
      DEMO_ACCOUNT_PW="${SUKOON_DEMO_PASSWORD}"
    else
      DEMO_ACCOUNT_PW="$(rand_password 16)"
      SUKOON_DEMO_PASSWORD="${DEMO_ACCOUNT_PW}"
      export SUKOON_DEMO_PASSWORD
      set_env_var "${REPO_DIR}/.env" "SUKOON_DEMO_PASSWORD" "${DEMO_ACCOUNT_PW}"
      info "Generated SUKOON_DEMO_PASSWORD in .env for seeded demo accounts."
    fi
  fi
  if [ -z "${DO_HOST_NGINX}" ]; then
    if [ "${DO_SETUP_VM}" = "no" ]; then DO_HOST_NGINX="no"; else DO_HOST_NGINX="yes"; fi
  fi
  if [ -z "${DO_TLS}" ]; then
    if [ "${DO_HOST_NGINX}" = "yes" ] && ! is_ipv4_or_local "${TENANT_PRIMARY_DOMAIN:-localhost}"; then
      DO_TLS="yes"
    else
      DO_TLS="no"
    fi
  fi
  if [ -z "${DO_FIREWALL}" ]; then
    if [ "${DO_SETUP_VM}" = "yes" ] || [ "${IS_FRESH_DB}" = "yes" ]; then
      DO_FIREWALL="yes"
    else
      DO_FIREWALL="no"
    fi
  fi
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
  echo "  Domain / Host  : ${TENANT_PRIMARY_DOMAIN}"
  echo "  LiveKit URL    : ${LIVEKIT_URL}"
  echo "  Update scope   : $(scope_description)"
  echo "  Pre-DB backup  : ${DO_BACKUP}"
  echo "  Run migrations : ${DO_MIGRATE}"
  echo "  First-time init: ${DO_BOOTSTRAP}"
  echo "  Seed demo accts: ${DO_SEED_DEMO}"
  echo "  Host Nginx     : ${DO_HOST_NGINX}"
  echo "  HTTPS Certbot  : ${DO_TLS}"
  echo "  UFW firewall   : ${DO_FIREWALL}"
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
  dirty="$(run_git status --porcelain --untracked-files=no)"
  if [ -n "${dirty}" ]; then
    error "Tracked files have local uncommitted modifications on this VM:"
    printf "%s\n" "${dirty}"
    error "Commit, stash, or discard local changes before pulling, or re-run with --skip-pull."
    exit 1
  fi

  local before_sha after_sha
  before_sha="$(run_git rev-parse --short HEAD)"

  info "Fetching '${BRANCH}' from '${REPO_INPUT}'..."
  run_git fetch "${REPO_INPUT}" "${BRANCH}"

  local current_branch
  current_branch="$(run_git symbolic-ref --short HEAD 2>/dev/null || echo "")"
  if [ "${current_branch}" != "${BRANCH}" ]; then
    if run_git show-ref --verify --quiet "refs/heads/${BRANCH}"; then
      run_git checkout "${BRANCH}"
    else
      run_git checkout -b "${BRANCH}" FETCH_HEAD
    fi
  fi

  if ! run_git merge --ff-only FETCH_HEAD; then
    if [ "${AUTO_YES}" != "yes" ] && [ -t 0 ]; then
      warn "Local branch '${BRANCH}' diverged from '${REPO_INPUT}/${BRANCH}'."
      local do_reset
      do_reset="$(ask_yes_no "Reset local branch cleanly to remote FETCH_HEAD?" "yes")"
      if [ "${do_reset}" = "yes" ]; then
        run_git reset --hard FETCH_HEAD
      else
        error "Aborted due to diverged git history."
        exit 1
      fi
    else
      error "Cannot fast-forward '${BRANCH}'. Re-run interactively or run 'git reset --hard FETCH_HEAD' first."
      exit 1
    fi
  fi
  after_sha="$(run_git rev-parse --short HEAD)"

  if [ "${before_sha}" = "${after_sha}" ]; then
    success "Already up to date at commit ${after_sha}."
  else
    success "Updated from ${before_sha} to ${after_sha}:"
    run_git log --oneline "${before_sha}..${after_sha}"
  fi
}

build_services() {
  if [ "${SCOPE}" = "config" ]; then
    info "Skipping Docker image builds (config/portal scope)."
    return 0
  fi

  local build_flags=()
  [ "${NO_CACHE}" = "yes" ] && build_flags+=(--no-cache)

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
  "${DC[@]}" up -d --wait --wait-timeout 120 db redis
  success "Database and Redis are healthy."
}

run_migrations() {
  if [ "${DO_MIGRATE}" != "yes" ] && [ "${DO_BOOTSTRAP}" != "yes" ] && [ "${ENV_DOMAIN_CHANGED}" != "yes" ]; then
    return 0
  fi

  ensure_infra

  if [ "${DO_MIGRATE}" = "yes" ]; then
    header "Applying database migrations"
    "${DC[@]}" run --rm --no-deps -T migrate < /dev/null
    success "Database migrations finished."
  fi

  if [ "${DO_BOOTSTRAP}" = "yes" ] || [ "${ENV_DOMAIN_CHANGED}" = "yes" ]; then
    if [ "${DO_MIGRATE}" != "yes" ] && [ "${IS_FRESH_DB}" = "yes" ]; then
      error "Tenant provisioning requires migrations. Use --migrate with --bootstrap."
      exit 1
    fi
    header "Syncing tenant domains and provisioning"
    "${DC[@]}" run --rm --no-deps -T provision < /dev/null
    success "Tenant domain sync finished."
  fi
}

launch_services() {
  header "Launching services"
  local wait_flags=(-d --no-build --wait --wait-timeout 180)

  case "${SCOPE}" in
    all)
      "${DC[@]}" up "${wait_flags[@]}" db redis livekit api admin celery scheduler patient practitioner gateway
      ;;
    backend)
      "${DC[@]}" up "${wait_flags[@]}" api celery scheduler admin livekit gateway
      ;;
    frontend)
      "${DC[@]}" up "${wait_flags[@]}" patient practitioner gateway
      ;;
    config)
      if [ "${ENV_DOMAIN_CHANGED}" = "yes" ]; then
        "${DC[@]}" up "${wait_flags[@]}" --force-recreate api celery scheduler gateway
      else
        "${DC[@]}" up "${wait_flags[@]}" --no-deps --force-recreate gateway
      fi
      ;;
  esac
  success "Services are ready."
}

sync_runtime() {
  if [ "${SCOPE}" != "all" ] && [ "${SCOPE}" != "backend" ] && [ "${DO_BOOTSTRAP}" != "yes" ] && [ "${ENV_DOMAIN_CHANGED}" != "yes" ]; then
    return 0
  fi
  ensure_infra
  "${DC[@]}" up -d --wait --wait-timeout 120 livekit
  header "Syncing LiveKit, URLs and Sukoon counselling data"
  local sync_args=(python manage.py sync_sukoon --all-tenants --check-livekit)
  if [ "${DO_SEED_DEMO}" = "yes" ]; then
    sync_args+=(--seed-demo)
  fi
  "${DC[@]}" run --rm --no-deps -T sync "${sync_args[@]}" < /dev/null
}

configure_host_nginx() {
  if [ "${DO_HOST_NGINX}" != "yes" ] || ! command -v nginx >/dev/null 2>&1; then
    return 0
  fi

  header "Configuring host Nginx reverse proxy"
  local domain="${TENANT_PRIMARY_DOMAIN}"
  local gw_port="${GATEWAY_PORT:-8090}"
  local lk_port="${LIVEKIT_PORT:-7880}"
  local lk_host=""
  lk_host="$(printf "%s" "${LIVEKIT_URL:-}" | sed -E 's|^https?://||; s|[:/].*$||')"

  local avail_file="/etc/nginx/sites-available/sukoon"
  local enabled_link="/etc/nginx/sites-enabled/sukoon"

  # Preserve existing Certbot-managed SSL config on repeat deploys unless --reconfigure
  if [ -f "${avail_file}" ] && grep -q "managed by Certbot" "${avail_file}" && [ "${RECONFIGURE}" != "yes" ]; then
    info "Keeping existing Certbot-managed ${avail_file}."
  else
    local tmp_conf
    tmp_conf="$(mktemp)"
    cat > "${tmp_conf}" <<EOF
map \$http_upgrade \$sukoon_host_connection {
    default upgrade;
    '' close;
}

limit_req_zone \$binary_remote_addr zone=sukoon_auth:10m rate=10r/m;

server {
    listen 80;
    server_name ${domain};

    client_max_body_size 50M;

    location ~* (^/\.|\.(env|git|hg|svn|sql|bak|swp|php)\$|wp-config|phpinfo) {
        access_log off;
        return 444;
    }

    location ~* ^/(api/auth/|en/admin/login) {
        limit_req zone=sukoon_auth burst=20 nodelay;
        proxy_pass http://127.0.0.1:${gw_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location / {
        proxy_pass http://127.0.0.1:${gw_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_read_timeout 3600s;
        proxy_set_header Connection \$sukoon_host_connection;
    }
}
EOF

    if [ -n "${lk_host}" ] && [ "${lk_host}" != "${domain}" ] && ! is_ipv4_or_local "${lk_host}"; then
      cat >> "${tmp_conf}" <<EOF

server {
    listen 80;
    server_name ${lk_host};

    location / {
        proxy_pass http://127.0.0.1:${lk_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_read_timeout 3600s;
        proxy_set_header Connection \$sukoon_host_connection;
    }
}
EOF
    fi

    run_root install -m 0644 "${tmp_conf}" "${avail_file}"
    rm -f "${tmp_conf}"
  fi

  run_root ln -sf "${avail_file}" "${enabled_link}"
  if [ -e /etc/nginx/sites-enabled/default ]; then
    run_root rm -f /etc/nginx/sites-enabled/default
  fi

  run_root nginx -t
  if command -v systemctl >/dev/null 2>&1; then
    run_root systemctl enable --now nginx >/dev/null 2>&1 || run_root systemctl start nginx
    run_root systemctl reload nginx
  else
    run_root nginx -s reload
  fi
  success "Host Nginx configured and reloaded."
}

configure_tls() {
  if [ "${DO_TLS}" != "yes" ] || [ "${DO_HOST_NGINX}" != "yes" ]; then
    return 0
  fi
  if ! command -v certbot >/dev/null 2>&1; then
    warn "certbot is not installed; skipping TLS setup."
    return 0
  fi

  local domain="${TENANT_PRIMARY_DOMAIN}"
  if is_ipv4_or_local "${domain}"; then
    info "Skipping Certbot TLS (IP/localhost host)."
    return 0
  fi

  local lk_host=""
  lk_host="$(printf "%s" "${LIVEKIT_URL:-}" | sed -E 's|^https?://||; s|[:/].*$||')"
  local cert_args=(-d "${domain}")
  if [ -n "${lk_host}" ] && [ "${lk_host}" != "${domain}" ] && ! is_ipv4_or_local "${lk_host}"; then
    cert_args+=(-d "${lk_host}")
  fi

  if [ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ]; then
    info "TLS certificate already exists for ${domain}."
    return 0
  fi

  header "Provisioning HTTPS TLS certificate with Certbot"
  local email="${SUPERUSER_EMAIL:-admin@${domain}}"
  if run_root certbot --nginx --non-interactive --agree-tos --email "${email}" --redirect "${cert_args[@]}"; then
    success "HTTPS TLS certificate installed for ${cert_args[*]// -d / }."
  elif [ -n "${lk_host}" ] && [ "${lk_host}" != "${domain}" ] && ! is_ipv4_or_local "${lk_host}"; then
    warn "Combined Certbot check failed (often because ${lk_host} DNS is not pointing to this VM yet). Trying ${domain} alone..."
    if run_root certbot --nginx --non-interactive --agree-tos --email "${email}" --redirect -d "${domain}"; then
      success "HTTPS TLS certificate installed for ${domain}."
      warn "Once ${lk_host} DNS points to this VM, run:"
      warn "  sudo certbot --nginx --agree-tos -m ${email} --redirect -d ${lk_host}"
    else
      warn "Certbot could not issue a certificate yet (DNS may not point to this VM)."
      warn "HTTP is still active. Once DNS A-records point here, run:"
      warn "  sudo certbot --nginx --agree-tos -m ${email} --redirect ${cert_args[*]}"
    fi
  else
    warn "Certbot could not issue a certificate yet (DNS may not point to this VM)."
    warn "HTTP is still active. Once DNS A-records point here, run:"
    warn "  sudo certbot --nginx --agree-tos -m ${email} --redirect ${cert_args[*]}"
  fi
}

configure_firewall() {
  if [ "${DO_FIREWALL}" != "yes" ] || ! command -v ufw >/dev/null 2>&1; then
    return 0
  fi

  header "Configuring UFW firewall rules"
  # Always allow SSH first before enabling UFW
  run_root ufw allow 22/tcp >/dev/null
  run_root ufw allow 80/tcp >/dev/null
  run_root ufw allow 443/tcp >/dev/null
  run_root ufw allow 7881/tcp >/dev/null
  run_root ufw allow 7882/udp >/dev/null
  run_root ufw allow 3478/udp >/dev/null
  run_root ufw allow 30000:30100/udp >/dev/null

  if [[ "${LIVEKIT_URL:-}" == http://*:${LIVEKIT_PORT:-7880}* ]]; then
    run_root ufw allow "${LIVEKIT_PORT:-7880}/tcp" >/dev/null
  fi
  if [ "${DO_HOST_NGINX}" != "yes" ]; then
    run_root ufw allow "${GATEWAY_PORT:-8090}/tcp" >/dev/null
  fi

  if run_root ufw status | grep -q "Status: inactive"; then
    run_root ufw --force enable >/dev/null
  fi
  success "UFW firewall rules active (SSH, 80, 443, LiveKit RTC/TURN)."
}

verify_deployment() {
  header "Verifying service health"
  local port="${GATEWAY_PORT:-8090}" domain="${TENANT_PRIMARY_DOMAIN}"
  local path status
  "${DC[@]}" ps
  # Docker DNS can briefly leave Nginx using a replaced container's address.
  for path in / /en/admin/login/ /student/ /student/anonymous /counsellor/ /api/config/ /api/health/; do
    if ! status="$(curl -fsS --max-time 5 --retry 6 --retry-connrefused \
      --retry-delay 5 --retry-max-time 35 -o /dev/null -w '%{http_code}' \
      -H "Host: ${domain}" "http://127.0.0.1:${port}${path}")"; then
      error "Gateway check failed for ${domain}${path} (HTTP ${status:-000}). Check Compose logs for gateway, patient, practitioner, admin, and api."
      return 1
    fi
    printf "  %-24s HTTP %s\n" "${path}" "${status}"
  done

  if ! curl -fsS --max-time 10 -o /dev/null "http://127.0.0.1:${LIVEKIT_PORT:-7880}/"; then
    error "Local LiveKit signalling health check failed."
    return 1
  fi

  if [ "${DO_HOST_NGINX}" = "yes" ] && command -v nginx >/dev/null 2>&1; then
    if [ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ]; then
      if ! status="$(curl -fsSk --max-time 10 -o /dev/null -w '%{http_code}' --resolve "${domain}:443:127.0.0.1" "https://${domain}/api/health/")"; then
        error "Host Nginx HTTPS proxy check failed for ${domain}."
        return 1
      fi
      printf "  %-24s HTTP %s\n" "host-nginx https" "${status}"
    else
      if ! status="$(curl -fsS --max-time 10 -o /dev/null -w '%{http_code}' -H "Host: ${domain}" "http://127.0.0.1/api/health/")"; then
        error "Host Nginx proxy check failed on port 80 for ${domain}."
        return 1
      fi
      printf "  %-24s HTTP %s\n" "host-nginx http" "${status}"
    fi
  fi

  success "Gateway routes, host proxy, and LiveKit signalling responded."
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
  if [ "${RECONFIGURE}" = "yes" ] && [ -f /etc/haproxy/sukoon-cert-lineage ]; then
    error "This host has a TURN/TLS proxy. Update its HTTPS and TURN certificate configuration together before using --reconfigure."
    return 1
  fi
  preflight
  prompt_options
  confirm_plan
  backup_database
  pull_code
  build_services
  ensure_vapid_keys
  run_migrations
  sync_runtime
  launch_services
  configure_host_nginx
  configure_tls
  configure_firewall
  verify_deployment
  cleanup_images

  local proto="https"
  if is_ipv4_or_local "${TENANT_PRIMARY_DOMAIN:-}" && [ "${DO_TLS}" != "yes" ]; then
    proto="http"
  elif [ "${DO_HOST_NGINX}" = "yes" ] && [ ! -f "/etc/letsencrypt/live/${TENANT_PRIMARY_DOMAIN}/fullchain.pem" ]; then
    proto="http"
  fi
  local port_suffix=""
  if [ "${DO_HOST_NGINX}" != "yes" ] && [ "${GATEWAY_PORT:-8090}" != "80" ]; then
    port_suffix=":${GATEWAY_PORT:-8090}"
  fi

  header "Deployment Finished"
  echo "Site URL    : ${proto}://${TENANT_PRIMARY_DOMAIN}${port_suffix}"
  echo "Env file    : ${REPO_DIR}/.env"
  if [ -n "${SUPERUSER_EMAIL:-}" ]; then
    if [ -n "${GENERATED_ADMIN_PW}" ]; then
      echo "Admin login : ${SUPERUSER_EMAIL} / ${GENERATED_ADMIN_PW} (saved in .env)"
    else
      echo "Admin login : ${SUPERUSER_EMAIL} (password in ${REPO_DIR}/.env -> SUPERUSER_PASSWORD)"
    fi
  fi
  if [ "${DO_SEED_DEMO}" = "yes" ]; then
    echo "Counsellors : ananya.sharma@nitsri.ac.in | aarav.mehta@nitsri.ac.in | kavita.kaul@nitsri.ac.in"
    echo "Student     : student1@nitsri.ac.in"
    echo "Demo pass   : ${DEMO_ACCOUNT_PW:-saved in .env -> SUKOON_DEMO_PASSWORD}"
  fi
  echo "View logs   : ${DC[*]} logs -f --tail=50 api gateway"
  echo "Backup cmd  : ${REPO_DIR}/deploy/scripts/backup-db.sh"
}

main "$@"

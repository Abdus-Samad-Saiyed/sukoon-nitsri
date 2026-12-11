#!/usr/bin/env bash
set -euo pipefail

if [[ ${EUID} != 0 || $# != 2 ]]; then
  printf 'Usage: sudo bash %s LIVEKIT_DNS_NAME CERTBOT_LINEAGE_NAME\n' "$0" >&2
  exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "${repo}"
domain=$1
lineage=/etc/letsencrypt/live/$2
site=/etc/nginx/sites-available/sukoon
override=docker-compose.yml:deploy/livekit-turn.compose.yml
env_file=.env
for binary in docker haproxy nginx openssl systemctl curl; do
  command -v "${binary}" >/dev/null || { printf 'Required for TURN/TLS: %s\n' "${binary}" >&2; exit 1; }
done
[[ -f "${env_file}" && -f "${site}" && -r "${lineage}/privkey.pem" ]]
openssl x509 -in "${lineage}/fullchain.pem" -noout -checkend 0 >/dev/null
openssl x509 -in "${lineage}/fullchain.pem" -noout -checkhost "${domain}" |
  grep -Fq 'does match certificate'
if ! grep -Fxq "LIVEKIT_URL=https://${domain}" "${env_file}"; then
  printf 'LIVEKIT_URL must use https://%s before enabling TURN/TLS.\n' "${domain}" >&2
  exit 1
fi
if grep -qE '^COMPOSE_FILE=' "${env_file}" && ! grep -Fxq "COMPOSE_FILE=${override}" "${env_file}"; then
  printf 'The existing COMPOSE_FILE needs deploy/livekit-turn.compose.yml appended to it.\n' >&2
  exit 1
fi
if grep -q '^LIVEKIT_BIND=' "${env_file}" && ! grep -Fxq 'LIVEKIT_BIND=127.0.0.1' "${env_file}"; then
  printf 'Set LIVEKIT_BIND=127.0.0.1 before enabling the public TLS proxy.\n' >&2
  exit 1
fi
livekit_id=$(docker compose ps -q livekit)
[[ -n "${livekit_id}" ]]
gateway=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "${livekit_id}")
old_image=$(docker inspect --format '{{.Config.Image}}' "${livekit_id}")

# Preserve the current vhost and project settings so the cutover can be reverted.
umask 077
backup=$(mktemp -d /var/backups/sukoon-turn.XXXXXX)
cp -p "${site}" "${backup}/nginx-site"
cp -p "${env_file}" "${backup}/env"
cp -p /etc/haproxy/haproxy.cfg "${backup}/haproxy.cfg"
printf 'Saved deployment settings in %s\n' "${backup}"

rollback() {
  local code=$?
  trap - ERR
  printf 'TURN setup failed. Restoring the previous project and proxy configuration.\n' >&2
  if ! grep -Fq 'listen 127.0.0.1:8443 ssl proxy_protocol;' "${backup}/nginx-site"; then
    systemctl disable --now haproxy || true
    rm -f /etc/letsencrypt/renewal-hooks/deploy/50-sukoon-haproxy
  fi
  cp -p "${backup}/env" "${env_file}"
  cp -p "${backup}/haproxy.cfg" /etc/haproxy/haproxy.cfg
  cp -p "${backup}/nginx-site" "${site}"
  systemctl reload nginx || true
  LIVEKIT_IMAGE="${old_image}" docker compose up -d --no-deps --wait --wait-timeout 120 livekit || true
  exit "${code}"
}
trap rollback ERR

install -d -m 0755 data
bash deploy/scripts/render-livekit-turn.sh "${domain}" "${gateway}" > "${backup}/livekit-turn.yaml"
install -m 0644 "${backup}/livekit-turn.yaml" data/livekit-turn.yaml
if ! grep -Fxq "COMPOSE_FILE=${override}" "${env_file}"; then
  printf '\nCOMPOSE_FILE=%s\n' "${override}" >> "${env_file}"
fi
if ! grep -q '^LIVEKIT_BIND=' "${env_file}"; then
  printf 'LIVEKIT_BIND=127.0.0.1\n' >> "${env_file}"
fi

if ! grep -Fq 'listen 127.0.0.1:8443 ssl proxy_protocol;' "${site}"; then
  grep -Eq '^[[:space:]]*listen 443 ssl;' "${site}" || {
    printf 'Expected an existing Certbot-managed Nginx HTTPS site.\n' >&2
    false
  }
  sed -E '/^[[:space:]]*listen 443 ssl;/c\    listen 127.0.0.1:8443 ssl proxy_protocol; # managed by Certbot\n    set_real_ip_from 127.0.0.1;\n    real_ip_header proxy_protocol;\n    port_in_redirect off;' \
    "${site}" > "${backup}/nginx-turn-site"
  install -m 0644 "${backup}/nginx-turn-site" "${site}"
fi

install -m 0644 deploy/haproxy/sukoon-turn.cfg /etc/haproxy/haproxy.cfg
printf '%s\n' "${lineage}" > /etc/haproxy/sukoon-cert-lineage
install -m 0755 deploy/scripts/refresh-turn-certificate.sh /etc/letsencrypt/renewal-hooks/deploy/50-sukoon-haproxy

bash deploy/scripts/refresh-turn-certificate.sh
nginx -t
docker compose config --quiet
docker compose up -d --no-deps --wait --wait-timeout 120 livekit
systemctl reload nginx
systemctl enable --now haproxy
curl -fsS --retry 4 --retry-connrefused --max-time 8 --resolve "${domain}:443:127.0.0.1" "https://${domain}/" >/dev/null
trap - ERR
printf 'TURN/TLS is installed on %s:443. Run the browser transport smoke to verify media.\n' "${domain}"

#!/usr/bin/env bash
set -euo pipefail

lineage_file=/etc/haproxy/sukoon-cert-lineage
read -r lineage < "${lineage_file}"
if [[ -n "${RENEWED_LINEAGE:-}" && "${RENEWED_LINEAGE}" != "${lineage}" ]]; then
  exit 0
fi

umask 077
pem=$(mktemp /etc/haproxy/.sukoon-pem.XXXXXX)
trap 'rm -f "${pem}"' EXIT
cat "${lineage}/fullchain.pem" "${lineage}/privkey.pem" > "${pem}"
openssl x509 -in "${pem}" -noout -checkend 0 >/dev/null
mv -f "${pem}" /etc/haproxy/sukoon.pem
haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null
if systemctl is-active --quiet haproxy; then
  systemctl reload haproxy
fi

#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]+$ || ! "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Usage: %s LIVEKIT_DNS_NAME COMPOSE_BRIDGE_GATEWAY_IP\n' "$0" >&2
  exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
awk -v domain="$1" -v gateway="$2" '
  /^turn:$/ {
    print
    print "  domain: " domain
    print "  tls_port: 5349"
    print "  external_tls: true"
    print "  proxy_protocol: true"
    print "  proxy_protocol_trusted_cidrs:"
    print "    - " gateway "/32"
    print "    - 127.0.0.1/32"
    next
  }
  { print }
' "${repo}/livekit/livekit.yaml"

#!/usr/bin/env bash
# Hours left on the TLS certificate. Exits non-zero below WARN_HOURS.
#
#   deploy/check-cert.sh [address]
set -euo pipefail

WARN_HOURS=${WARN_HOURS:-336}   # 14 days
ADDR=${1:-${SITE_ADDR:-berdam.dev}}

# No SNI for a bare IP address.
sni=()
[[ "$ADDR" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || sni=(-servername "$ADDR")

end=$(echo \
  | openssl s_client -connect "$ADDR:443" "${sni[@]}" 2>/dev/null \
  | openssl x509 -noout -enddate 2>/dev/null \
  | cut -d= -f2)

if [[ -z "$end" ]]; then
  echo "$(date -Is) FAIL could not read a certificate from $ADDR:443" >&2
  exit 2
fi

left=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 3600 ))

if (( left < WARN_HOURS )); then
  echo "$(date -Is) WARN $ADDR certificate expires in ${left}h (< ${WARN_HOURS}h) -- renewal is failing; check: journalctl -u caddy --since '2 days ago'" >&2
  exit 1
fi

echo "$(date -Is) ok $ADDR certificate valid for ${left}h"

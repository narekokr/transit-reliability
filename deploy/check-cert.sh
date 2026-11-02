#!/usr/bin/env bash
# How long has the TLS certificate got left?
#
#   deploy/check-cert.sh [address]
#
# The certificate is a Let's Encrypt IP-address certificate, which lives 160
# hours -- just under seven days. Caddy renews at about two thirds of that, so
# a healthy machine never drops below roughly 55 hours remaining. Anything
# lower means renewal has been failing for a day or more, and there is less
# than a weekend to notice before the site stops answering.
#
# Exits non-zero below WARN_HOURS so cron mails on it, and so it can be used as
# a check rather than only read.
set -euo pipefail

WARN_HOURS=${WARN_HOURS:-48}
META="http://metadata.google.internal/computeMetadata/v1/instance"
ADDR=${1:-${SITE_ADDR:-}}
if [[ -z "$ADDR" ]]; then
  ADDR=$(curl -fsS -H "Metadata-Flavor: Google" \
         "$META/network-interfaces/0/access-configs/0/external-ip")
fi

# SNI is defined for host names, not addresses: sending it for an IP is wrong
# and some servers reject it. Caddy matches the IP site without it.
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

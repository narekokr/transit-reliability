#!/usr/bin/env bash
# How long has the TLS certificate got left?
#
#   deploy/check-cert.sh [address]
#
# The certificate is an ordinary Let's Encrypt 90-day certificate, renewed by
# Caddy at around day 60, so a healthy machine never drops below roughly 30
# days (720h) remaining. Below 14 days renewal has been failing for a fortnight
# and wants looking at -- but there is no longer any great hurry.
#
# This mattered much more before 2026-11-02, when the site was a bare IP on a
# 160-hour certificate and a broken renewal went dark inside a week.
#
# Exits non-zero below WARN_HOURS so cron mails on it, and so it can be used as
# a check rather than only read.
set -euo pipefail

WARN_HOURS=${WARN_HOURS:-336}   # 14 days
ADDR=${1:-${SITE_ADDR:-berdam.dev}}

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

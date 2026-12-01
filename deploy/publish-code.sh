#!/usr/bin/env bash
# Copy changed Python to the VM and restart the services that run it.
#
#   deploy/publish-code.sh api.py
#   deploy/publish-code.sh scraper_db.py config.py
#   deploy/publish-code.sh --restart-only scraper_db.py
#
# Each file is backed up before it is replaced.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."

VM=${VM:-instance-20260924-171630}
ZONE=${ZONE:-europe-west1-b}
VM_USER=${VM_USER:-narek_okroyan}
APP_DIR=${APP_DIR:-'~/Thesis'}

RESTART_ONLY=0
if [ "${1:-}" = "--restart-only" ]; then RESTART_ONLY=1; shift; fi
[ $# -gt 0 ] || { echo "usage: $0 [--restart-only] FILE..." >&2; exit 2; }

# Which units run which file. A file not listed is copied without a restart.
units_for() {
  case "$1" in
    api.py)                 echo "transit-api" ;;
    scraper_db.py|config.py) echo "transit-scraper@berlin transit-scraper@amsterdam" ;;
    *)                      echo "" ;;
  esac
}

UNITS=""
for f in "$@"; do
  [ -f "$f" ] || { echo "no such file: $f" >&2; exit 1; }
  u=$(units_for "$(basename "$f")")
  [ -n "$u" ] || echo "note: nothing restarts for $f"
  UNITS="$UNITS $u"
done
UNITS=$(printf '%s\n' $UNITS | sort -u | tr '\n' ' ')

if [ "$RESTART_ONLY" -eq 0 ]; then
  echo "==> uploading"
  for f in "$@"; do
    gcloud compute scp "$f" "$VM_USER@$VM:/tmp/$(basename "$f").new" --zone="$ZONE"
  done

  echo "==> installing"
  INSTALL=""
  for f in "$@"; do
    b=$(basename "$f")
    INSTALL="$INSTALL
      cp \"$b\" \"$b.bak-\$(date +%Y%m%d-%H%M%S)\"
      cp /tmp/$b.new \"$b\"
      rm -f /tmp/$b.new
      python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' \"$b\""
  done
  gcloud compute ssh "$VM_USER@$VM" --zone="$ZONE" --command="set -e
    cd $APP_DIR
    $INSTALL
    echo installed"
fi

if [ -n "${UNITS// /}" ]; then
  echo "==> restarting:$UNITS"
  gcloud compute ssh "$VM_USER@$VM" --zone="$ZONE" --command="set -e
    sudo systemctl restart $UNITS
    sleep 4
    for u in $UNITS; do printf '%s %s\n' \"\$u\" \"\$(systemctl is-active \"\$u\")\"; done"
fi

echo "==> done"

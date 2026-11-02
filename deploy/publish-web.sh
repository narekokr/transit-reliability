#!/usr/bin/env bash
# Build the React app and put it behind Caddy on the VM.
#
#   deploy/publish-web.sh
#
# The bundle is built here, not on the VM: node is not installed there and a
# 2 GB npm tree has no business on a machine whose disk is the constraint.
# client/.env.production sets VITE_API empty, so the build calls /api/...
# relatively and Caddy serves both halves from one origin.
#
# The new files are unpacked beside the live ones and swapped in with a mv, so
# a dropped connection halfway through leaves the old site serving rather than
# half of the new one.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."

VM=${VM:-instance-20260924-171630}
ZONE=${ZONE:-europe-west1-b}
VM_USER=${VM_USER:-narek_okroyan}
WEBROOT=${WEBROOT:-/var/www/transit}
TARBALL=$(mktemp -t transit-web-XXXXXX.tgz)
trap 'rm -f "$TARBALL"' EXIT

echo "==> building"
npm --prefix client run build

# Guard against publishing a build that still points at a laptop: it would
# work on this machine and fail for everyone else.
if grep -rqF "127.0.0.1:8000" client/dist/assets/ 2>/dev/null; then
  echo "built bundle still contains 127.0.0.1:8000 -- is client/.env.production present?" >&2
  exit 1
fi

echo "==> uploading"
tar -C client/dist -czf "$TARBALL" .
gcloud compute scp "$TARBALL" "$VM_USER@$VM:/tmp/transit-web.tgz" --zone="$ZONE"

echo "==> swapping in"
gcloud compute ssh "$VM_USER@$VM" --zone="$ZONE" --command="set -e
  sudo rm -rf '$WEBROOT.new'
  sudo mkdir -p '$WEBROOT.new'
  sudo tar -C '$WEBROOT.new' -xzf /tmp/transit-web.tgz
  sudo rm -rf '$WEBROOT.old'
  # Not '[ -d ] && mv': under set -e a false test is a failed command, and the
  # very first publish, when the directory does not exist yet, would abort here.
  if [ -d '$WEBROOT' ]; then sudo mv '$WEBROOT' '$WEBROOT.old'; fi
  sudo mv '$WEBROOT.new' '$WEBROOT'
  sudo rm -rf '$WEBROOT.old' /tmp/transit-web.tgz
  echo published"

echo "==> done"

#!/usr/bin/env bash
# Provision a fresh Ubuntu 24.04 VM to collect transit data.
#
#   git clone <repo> ~/Thesis && cd ~/Thesis && sudo bash deploy/provision.sh
#
# Idempotent. Installs PostgreSQL 17 (PGDG) with PostGIS, builds the schema
# from schema.sql plus every migration in order, installs both scrapers and the
# API as systemd services, schedules the cron jobs and sets up Caddy. It does
# not migrate existing data.

set -euo pipefail

APP_USER="${SUDO_USER:-$(id -un)}"
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_NAME="transitdb"
DB_USER="postgres"
# Generated once and written to .env; re-runs reuse it.
if [[ -f "$APP_DIR/.env" ]] && grep -q '^PGPASSWORD=' "$APP_DIR/.env"; then
  DB_PASS="$(grep '^PGPASSWORD=' "$APP_DIR/.env" | cut -d= -f2-)"
else
  DB_PASS="$(openssl rand -hex 16)"
fi
VENV="$APP_DIR/.venv"
PY="$VENV/bin/python3"

log() { echo -e "\n=== $* ==="; }

if [[ $EUID -ne 0 ]]; then
  echo "run with sudo: sudo bash deploy/provision.sh" >&2
  exit 1
fi

log "Packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates gnupg lsb-release python3-venv \
                      python3-pip unzip cron ufw openssl \
                      debian-keyring debian-archive-keyring apt-transport-https

if [[ ! -f /etc/apt/sources.list.d/pgdg.list ]]; then
  install -d /usr/share/postgresql-common/pgdg
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
https://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
    > /etc/apt/sources.list.d/pgdg.list
  apt-get update -qq
fi
apt-get install -y -qq postgresql-17 postgresql-17-postgis-3
systemctl enable --now postgresql

# Exactly one of deploy/postgres-{2gb,8gb}.conf is installed as
# conf.d/10-pg.conf. PG_CONF selects it.
PG_CONF=${PG_CONF:-postgres-8gb.conf}
PG_ETC=$(dirname "$(sudo -u postgres psql -At -c 'show config_file')")
install -o postgres -g postgres -m 644 \
        "$APP_DIR/deploy/$PG_CONF" "$PG_ETC/conf.d/10-pg.conf"

# postgresql.auto.conf (ALTER SYSTEM) overrides conf.d. Print what is there
# before clearing it.
sudo -u postgres psql -At -c 'show data_directory' \
  | xargs -I{} sh -c 'grep -v "^#" {}/postgresql.auto.conf 2>/dev/null' \
  | sed 's/^/  discarding from postgresql.auto.conf: /' || true
sudo -u postgres psql -q -c 'alter system reset all'

systemctl restart postgresql

log "Configuration"
if [[ ! -f "$APP_DIR/.env" ]]; then
  cat > "$APP_DIR/.env" <<ENVEOF
PGHOST=localhost
PGPORT=5432
PGDATABASE=$DB_NAME
PGUSER=$DB_USER
PGPASSWORD=$DB_PASS
# Both publishers ask for a contact address; VBB returns 403 without one.
CONTACT_EMAIL=${CONTACT_EMAIL:-}
ENVEOF
  echo "wrote $APP_DIR/.env"
else
  echo ".env already present, leaving it alone"
fi
chown "$APP_USER" "$APP_DIR/.env"; chmod 600 "$APP_DIR/.env"

log "Database"
sudo -u postgres psql -tAc "ALTER USER $DB_USER WITH PASSWORD '$DB_PASS';" >/dev/null
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1; then
  sudo -u postgres createdb "$DB_NAME"
  echo "created $DB_NAME"
else
  echo "$DB_NAME already exists, leaving it alone"
fi

log "Schema"
# schema.sql, then the migrations in filename order.
export PGPASSWORD="$DB_PASS"
psql_q() { psql -v ON_ERROR_STOP=1 -q -U "$DB_USER" -h localhost -d "$DB_NAME" "$@"; }

# Migrations are applied once and recorded; several are not safe to replay.
psql_q -c "CREATE TABLE IF NOT EXISTS schema_migrations (
             filename   TEXT PRIMARY KEY,
             applied_at TIMESTAMPTZ NOT NULL DEFAULT now())"

apply_once() {
  local f="$1" name; name="$(basename "$f")"
  if [[ -n "$(psql_q -tAc "SELECT 1 FROM schema_migrations WHERE filename='$name'")" ]]; then
    echo "  skip    $name (already applied)"
    return
  fi
  echo "  applying $name"
  psql_q -f "$f"
  psql_q -c "INSERT INTO schema_migrations (filename) VALUES ('$name')"
}

apply_once "$APP_DIR/schema.sql"
for f in "$APP_DIR"/migrations/*.sql; do apply_once "$f"; done

log "Python environment"
sudo -u "$APP_USER" python3 -m venv "$VENV" 2>/dev/null || true
sudo -u "$APP_USER" "$VENV/bin/pip" install -q --upgrade pip
# One venv for the scrapers and the API.
sudo -u "$APP_USER" "$VENV/bin/pip" install -q \
     gtfs-realtime-bindings requests psycopg2-binary \
     fastapi uvicorn

log "Static GTFS"
# The scrapers need routes loaded before they start.
sudo -u "$APP_USER" env HOME="/home/$APP_USER" "$PY" "$APP_DIR/refresh_static.py"

log "Services"
sed -e "s|^User=.*|User=$APP_USER|" \
    -e "s|^WorkingDirectory=.*|WorkingDirectory=$APP_DIR|" \
    -e "s|^ExecStart=.*|ExecStart=$PY -u $APP_DIR/scraper_db.py --city %i|" \
    "$APP_DIR/deploy/transit-scraper@.service" \
    > /etc/systemd/system/transit-scraper@.service

sed -e "s|^User=.*|User=$APP_USER|" \
    -e "s|^WorkingDirectory=.*|WorkingDirectory=$APP_DIR|" \
    -e "s|^ExecStart=.*|ExecStart=$VENV/bin/uvicorn api:app --host 127.0.0.1 --port 8000 --workers 2|" \
    "$APP_DIR/deploy/transit-api.service" \
    > /etc/systemd/system/transit-api.service

systemctl daemon-reload
systemctl enable --now transit-scraper@berlin transit-scraper@amsterdam
systemctl enable --now transit-api

log "Scheduled jobs"
mkdir -p "$APP_DIR/logs"; chown "$APP_USER" "$APP_DIR/logs"
CRON_REFRESH="17 * * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_static.lock $PY refresh_static.py >> $APP_DIR/logs/refresh_static.log 2>&1"
CRON_PRUNE="40 3 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_prune.lock $PY prune.py >> $APP_DIR/logs/prune.log 2>&1"
# Cron jobs source .env themselves; ON_ERROR_STOP makes a failed psql script
# exit non-zero.
#
# Transfer survival is incremental: the nightly job computes the days not yet
# stored and rolls the counts up. The pair set and route patterns come from
# the static timetable and rebuild weekly, on Sunday before the daily job.
CRON_PAIRS="35 2 * * 0 cd $APP_DIR && /usr/bin/flock -n /tmp/transit_pairs.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/transfer_pairs.sql' >> $APP_DIR/logs/transfer_pairs.log 2>&1"
CRON_COUNTS="10 4 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_journey.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/transfer_counts.sql -f metrics/transfer_rollup.sql' >> $APP_DIR/logs/transfer_counts.log 2>&1"
# Network punctuality: medians, so the whole window is rebuilt every night.
CRON_NETWORK="40 3 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_network.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/network_rollup.sql' >> $APP_DIR/logs/network_rollup.log 2>&1"
# Per-stop punctuality for the map, incremental. Runs after the transfer job.
CRON_STOPS="25 4 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_stops.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/stop_counts.sql' >> $APP_DIR/logs/stop_counts.log 2>&1"
# Certificate check every morning; exits non-zero when it is running out.
CRON_CERT="5 6 * * * cd $APP_DIR && deploy/check-cert.sh >> $APP_DIR/logs/check_cert.log 2>&1"

# Replace previous copies of our lines and keep the rest. The `|| true` is
# needed: with no crontab yet, `crontab -l` and grep both exit 1.
{ sudo -u "$APP_USER" crontab -l 2>/dev/null \
    | grep -v -e refresh_static.py -e prune.py -e journey.sql \
                -e transfer_pairs.sql -e transfer_counts.sql \
                -e network_rollup.sql -e stop_counts.sql \
                -e check-cert.sh || true
  echo "$CRON_REFRESH"; echo "$CRON_PRUNE"
  echo "$CRON_PAIRS";   echo "$CRON_COUNTS"; echo "$CRON_NETWORK"
  echo "$CRON_STOPS";   echo "$CRON_CERT" ; } \
  | sudo -u "$APP_USER" crontab -

systemctl enable --now cron
echo "installed cron jobs:"
sudo -u "$APP_USER" crontab -l

log "Web"
# Caddy from its own repository; Ubuntu's lags.
if [[ ! -f /etc/apt/sources.list.d/caddy-stable.list ]]; then
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
    | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
    > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
fi
apt-get install -y -qq caddy

# Hostname to serve. Its A record, and the one for www, must already point at
# this machine or no certificate can be issued.
SITE_ADDR=${SITE_ADDR:-berdam.dev}

install -d -o "$APP_USER" -g "$APP_USER" /var/www/transit
install -d -o caddy -g caddy /var/log/caddy
sed "s|__SITE_ADDR__|$SITE_ADDR|g" "$APP_DIR/deploy/Caddyfile" > /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
# validate opens the access log as root; hand the directory back to caddy.
chown -R caddy:caddy /var/log/caddy
systemctl enable --now caddy
systemctl reload caddy
echo "serving on https://$SITE_ADDR"
echo "upload the built frontend with: deploy/publish-web.sh"

log "Firewall"
# Postgres is not exposed; use an SSH tunnel. Port 80 stays open for the
# ACME HTTP-01 challenge.
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null
ufw status | head -8

log "Done"
systemctl --no-pager --lines=3 status 'transit-scraper@*' || true
echo
echo "Check collection in a minute with:"
echo "  psql -U postgres -d $DB_NAME -c \"SELECT city, count(*), max(started_at) FROM ingestion_runs GROUP BY 1;\""

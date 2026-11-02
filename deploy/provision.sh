#!/usr/bin/env bash
# Provision a fresh Ubuntu VM to collect transit data.
#
#   git clone <repo> ~/Thesis && cd ~/Thesis && sudo bash deploy/provision.sh
#
# Idempotent: safe to re-run. Installs PostgreSQL 17 with PostGIS, builds the
# schema from schema.sql plus every migration in order, installs both scrapers
# as systemd services, and schedules the hourly static refresh and the nightly
# prune.
#
# It does NOT migrate existing data. Collection starts clean on this machine.
#
# Assumes Ubuntu 24.04. PostgreSQL 17 comes from the PGDG repo because Ubuntu
# ships 16, and the local development database is 17.7 — matching avoids
# dump/restore surprises later.

set -euo pipefail

APP_USER="${SUDO_USER:-$(id -un)}"
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_NAME="transitdb"
DB_USER="postgres"
# Generated once and written to .env, rather than shipping a known password to
# a machine with a public IP. Re-running provision.sh reuses what .env holds.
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

# Memory configuration. Exactly one of deploy/postgres-{2gb,8gb}.conf is
# installed as conf.d/10-pg.conf, so which configuration a measurement ran
# under is one file, and switching is one file plus one restart. PG_CONF
# selects it; the default matches the machine this script provisions.
PG_CONF=${PG_CONF:-postgres-8gb.conf}
PG_ETC=$(dirname "$(sudo -u postgres psql -At -c 'show config_file')")
install -o postgres -g postgres -m 644 \
        "$APP_DIR/deploy/$PG_CONF" "$PG_ETC/conf.d/10-pg.conf"

# ALTER SYSTEM writes postgresql.auto.conf in the data directory, which
# postgres includes *after* postgresql.conf and after conf.d -- so it
# overrides everything above and appears in neither file anyone would think to
# read. This server's original shared_buffers and work_mem had arrived that
# way, invisibly outranking conf.d. Print whatever is there before clearing
# it, so a re-run that discards a deliberate setting leaves a trace in the log
# rather than a mystery.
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
# schema.sql is the original single-city schema; the migrations then add the
# city dimension, derived columns, the transfer scaffolding and the trip-level
# cancellation flag. Running them in filename order reproduces the current
# database exactly. Each is written to be re-runnable.
export PGPASSWORD="$DB_PASS"
psql_q() { psql -v ON_ERROR_STOP=1 -q -U "$DB_USER" -h localhost -d "$DB_NAME" "$@"; }

# Migrations are applied once and recorded. They were written incrementally
# against a live database, so several are not safe to replay: 002 and 008 both
# redefine v_stop_events_clean with a different column list, which CREATE OR
# REPLACE VIEW refuses, and 006 adds named constraints that have no
# IF NOT EXISTS form. Tracking what ran is simpler and safer than making every
# historical migration replayable, and it means provision.sh can be re-run
# after an interruption without wrecking an existing database.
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
# fastapi and uvicorn belong to the API rather than the scrapers, but one venv
# per machine means every systemd unit names the same interpreter and there is
# only ever one place a missing import can be.
sudo -u "$APP_USER" "$VENV/bin/pip" install -q \
     gtfs-realtime-bindings requests psycopg2-binary \
     fastapi uvicorn

log "Static GTFS"
# refresh_static.py downloads whatever each publisher currently serves and
# loads it. The scrapers need routes present before they can filter, so this
# runs before they start.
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
# Transfer survival is a rolling measurement over the last 30 days, so it goes
# stale: a pair with 20 sightings today has 200 next week and a different
# percentage. Rebuilt nightly after the prune, so it never reads rows the prune
# is about to remove. ON_ERROR_STOP matters -- without it psql reports success
# after failing halfway and leaves a stale table in place.
# cron gives psql almost no environment, so it would try to connect as the
# unix user to a database of the same name. Sourcing .env inside the job
# keeps the password in the one file that is already mode 600 rather than
# copying it into the crontab.
# Transfer survival is incremental. The nightly job computes only the days
# not yet stored -- normally yesterday -- and rolls the stored counts up into
# the table the API reads. Recomputing the whole window from scratch took
# 4h13m on this VM; one day takes minutes and does not grow with the window.
#
# The pair set and the route patterns come from the static timetable, so they
# rebuild weekly with it rather than nightly. Sunday, before the daily job.
CRON_PAIRS="35 2 * * 0 cd $APP_DIR && /usr/bin/flock -n /tmp/transit_pairs.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/transfer_pairs.sql' >> $APP_DIR/logs/transfer_pairs.log 2>&1"
CRON_COUNTS="10 4 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_journey.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/transfer_counts.sql -f metrics/transfer_rollup.sql' >> $APP_DIR/logs/transfer_counts.log 2>&1"
# Network punctuality. A median cannot be summed out of daily medians the way
# a survival rate can be summed out of daily counts, so this one rebuilds the
# whole window every night. It is a single pass, which is what keeps that
# affordable; 2m23s locally over 5.7m observations.
CRON_NETWORK="40 3 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_network.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/network_rollup.sql' >> $APP_DIR/logs/network_rollup.log 2>&1"
# Per-stop punctuality, for the map. Incremental like the transfer counts and
# for the same reason: everything it stores is a count or a sum. It runs after
# them so that a night where the machine is busy delays the map rather than the
# metric the thesis is named for.
CRON_STOPS="25 4 * * * cd $APP_DIR && /usr/bin/flock -n /tmp/transit_stops.lock sh -c 'set -a; . ./.env; set +a; exec psql -v ON_ERROR_STOP=1 -q -f metrics/stop_counts.sql' >> $APP_DIR/logs/stop_counts.log 2>&1"
# The TLS certificate lives 160 hours, so a renewal that quietly stops working
# gives days of warning rather than months. Checked every morning; the script
# exits non-zero when it is running out, which is what makes cron notice.
CRON_CERT="5 6 * * * cd $APP_DIR && deploy/check-cert.sh >> $APP_DIR/logs/check_cert.log 2>&1"

# Replace any previous copies of our lines, keep everything else the user has.
#
# The `|| true` matters. On a machine with no crontab yet, `crontab -l` exits
# 1, and grep then finds nothing and exits 1 too. Under `set -euo pipefail`
# that killed the subshell before the echo lines ran, so crontab received an
# empty stdin and installed an EMPTY crontab: no error, no jobs, and the
# static feed silently never refreshed again.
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
# Caddy from its own repository rather than Ubuntu's, which lags: asking for
# the Let's Encrypt "shortlived" profile, and therefore getting a certificate
# for a bare IP at all, needs a 2026 build.
if [[ ! -f /etc/apt/sources.list.d/caddy-stable.list ]]; then
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
    | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
    > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
fi
apt-get install -y -qq caddy

# Which hostname to serve on and ask for a certificate for.
#
# Caddy cannot get a certificate until this name resolves to this machine:
# Let's Encrypt has to reach it on port 80 or 443 to prove you control it. So
# point the A record first and provision second. A failure here is harmless
# and retried, it just means no certificate yet.
#
# www.$SITE_ADDR must resolve here too -- the Caddyfile redirects it, and Caddy
# asks for a certificate covering it. Drop that block if you do not want www.
SITE_ADDR=${SITE_ADDR:-berdam.dev}

install -d -o "$APP_USER" -g "$APP_USER" /var/www/transit
install -d -o caddy -g caddy /var/log/caddy
sed "s|__SITE_ADDR__|$SITE_ADDR|g" "$APP_DIR/deploy/Caddyfile" > /etc/caddy/Caddyfile
# Catches a broken template before a reload takes the site down, the same way
# the postgres config is parsed before a restart rather than after one.
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
# validate does not merely parse: it loads the config, which opens the access
# log. Run as root that creates the file owned by root, and caddy -- which
# runs as its own user -- then cannot write to it and refuses to start, with a
# permission error about a directory that is plainly writable. Hand the whole
# directory back after validating.
chown -R caddy:caddy /var/log/caddy
systemctl enable --now caddy
systemctl reload caddy
echo "serving on https://$SITE_ADDR"
echo "upload the built frontend with: deploy/publish-web.sh"

log "Firewall"
# Postgres is never exposed; reach it from your laptop over an SSH tunnel:
#   ssh -L 5432:localhost:5432 <user>@<vm-ip>
# 80 is not only there to redirect to 443: ACME's HTTP-01 challenge is how the
# certificate gets issued and renewed, so closing it stops renewal and the site
# goes dark within the week.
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

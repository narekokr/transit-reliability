"""
Central configuration, read from the environment.

Every script imports DB_URL from here instead of hardcoding credentials.
Values come from a .env file beside this module, overridden by real environment
variables where set, so the VM can supply its own password without editing any
code.

Deliberately dependency-free: the scrapers run under systemd on a fresh VM and
adding python-dotenv would be one more thing to install before anything works.

    cp .env.example .env     # then edit
"""

import os

_HERE = os.path.dirname(os.path.abspath(__file__))
ENV_FILE = os.path.join(_HERE, ".env")


def load_env(path=ENV_FILE):
    """Load KEY=VALUE lines into os.environ without overwriting real env vars.

    A variable already set in the environment always wins, so systemd or a
    shell export can override the file rather than being silently ignored.
    """
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            key, value = key.strip(), value.strip()
            # tolerate quoted values, which people add out of habit
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            os.environ.setdefault(key, value)


load_env()

PGHOST = os.environ.get("PGHOST", "localhost")
PGPORT = os.environ.get("PGPORT", "5432")
PGDATABASE = os.environ.get("PGDATABASE", "transitdb")
PGUSER = os.environ.get("PGUSER", "postgres")
PGPASSWORD = os.environ.get("PGPASSWORD", "postgres")

# A full libpq connection string wins if given; otherwise it is assembled from
# the parts above.
DB_URL = os.environ.get("DATABASE_URL") or (
    f"dbname={PGDATABASE} user={PGUSER} password={PGPASSWORD} "
    f"host={PGHOST} port={PGPORT}"
)

# Contact address sent with every feed request. Both publishers ask for one,
# and VBB returns 403 without a User-Agent at all.
CONTACT_EMAIL = os.environ.get("CONTACT_EMAIL", "")
USER_AGENT = os.environ.get(
    "USER_AGENT",
    f"transit-thesis-scraper/1.0 ({CONTACT_EMAIL})" if CONTACT_EMAIL
    else "transit-thesis-scraper/1.0",
)

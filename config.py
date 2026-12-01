"""
Central configuration. Values come from a .env file beside this module;
real environment variables take precedence.

    cp .env.example .env     # then edit
"""

import os

_HERE = os.path.dirname(os.path.abspath(__file__))
ENV_FILE = os.path.join(_HERE, ".env")


def load_env(path=ENV_FILE):
    """Load KEY=VALUE lines into os.environ without overwriting variables
    already set.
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
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            os.environ.setdefault(key, value)


load_env()

PGHOST = os.environ.get("PGHOST", "localhost")
PGPORT = os.environ.get("PGPORT", "5432")
PGDATABASE = os.environ.get("PGDATABASE", "transitdb")
PGUSER = os.environ.get("PGUSER", "postgres")
PGPASSWORD = os.environ.get("PGPASSWORD", "postgres")

# DATABASE_URL wins if given; otherwise assembled from the parts above.
DB_URL = os.environ.get("DATABASE_URL") or (
    f"dbname={PGDATABASE} user={PGUSER} password={PGPASSWORD} "
    f"host={PGHOST} port={PGPORT}"
)

# Contact address sent with every feed request; VBB returns 403 without a
# User-Agent.
CONTACT_EMAIL = os.environ.get("CONTACT_EMAIL", "")
USER_AGENT = os.environ.get(
    "USER_AGENT",
    f"transit-thesis-scraper/1.0 ({CONTACT_EMAIL})" if CONTACT_EMAIL
    else "transit-thesis-scraper/1.0",
)

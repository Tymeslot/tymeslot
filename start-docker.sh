#!/bin/bash
#
# start-docker.sh - Initialize and start Tymeslot inside a Docker container
#
# This script runs inside the Docker container as the entry point. It:
#   1. Applies /app/data/.env (all but the database-selection keys), then sets
#      environment variables with sensible defaults
#   2. Resolves SECRET_KEY_BASE and DATA_ENCRYPTION_KEY, generating them on the
#      first start and keeping them on the data volume
#   3. Initializes PostgreSQL database (first run only)
#   4. Starts the PostgreSQL service
#   5. Creates database and user
#   6. Runs Ecto database migrations (passing all env vars to su command)
#   7. Starts the Phoenix web server (passing all env vars to su command)
#
# Important: All environment variables must be explicitly passed to 'su' commands
# because su creates a new shell that doesn't inherit parent environment variables.
#
# Note: This runs inside the container, NOT on the host machine

set -eu  # Exit on error and on undefined variables

# ==================== SECTION 0: Operator .env File ====================
# /app/data/.env lives on the persistent volume and is the defaults layer under
# anything passed with -e or --env-file, which still win. It is applied here,
# before the defaults below and the database detection, so a value set only in
# the file reaches both. Left to the release alone it arrived too late: by then
# this script had exported its own default, often an empty string, for every
# key it knows, and the release's reader leaves a key that is already set alone.
#
# The file is parsed, never sourced, by scripts/dotenv-reader.sh, the reader
# the release's own DotenvLoader is tested against.
#
# Which database the container uses, and which role the embedded cluster is
# created with, stay with the container environment: POSTGRES_USER,
# POSTGRES_DB, DATABASE_URL, DATABASE_HOST and DATABASE_PORT are container
# settings (-e flags or the compose environment), never .env settings. Earlier
# releases never read them from the file, so an existing install may carry a
# stale copy there; honouring it on upgrade would point migrations at an empty
# database (POSTGRES_DB) or flip the container to an unreachable external one
# (DATABASE_URL). POSTGRES_PASSWORD is honoured, and section 6 keeps the
# embedded cluster's role in step with it.
ENV_FILE=/app/data/.env
# shellcheck source=scripts/dotenv-reader.sh
. "$(dirname "$0")/dotenv-reader.sh"

CONTAINER_ONLY_KEYS="POSTGRES_USER POSTGRES_DB DATABASE_URL DATABASE_HOST DATABASE_PORT"
preset_keys=""
for key in $CONTAINER_ONLY_KEYS; do
    if [ -n "${!key+set}" ]; then
        preset_keys="$preset_keys $key"
    fi
done

loaded_keys=""
load_env_file "$ENV_FILE"

# Any container-only key the file supplied is put back the way it was.
ignored_keys=""
for key in $CONTAINER_ONLY_KEYS; do
    case " $preset_keys " in *" $key "*) continue ;; esac
    if [ -n "${!key+set}" ]; then
        unset "$key"
        ignored_keys="$ignored_keys $key"
    fi
done

applied_keys=""
for key in $loaded_keys; do
    case " $ignored_keys " in
        *" $key "*) ;;
        *) applied_keys="$applied_keys $key" ;;
    esac
done

if [ -n "$applied_keys" ]; then
    echo "✓ Loaded from $ENV_FILE:$applied_keys"
fi
if [ -n "$ignored_keys" ]; then
    echo "⚠ Ignored in $ENV_FILE:$ignored_keys"
    echo "  These choose the database and the embedded cluster's role, so they are"
    echo "  container settings (-e flags or the compose environment), not .env settings."
fi

# ==================== SECTION 1: Environment Variable Defaults ====================
# Set sensible defaults to avoid unbound variable errors when env vars are missing
# These can be overridden by passing -e flags to 'docker run' or in /app/data/.env
POSTGRES_USER=${POSTGRES_USER:-tymeslot}
# Left empty when unset: section 2C picks the password once it knows whether
# the database is the embedded one.
POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-}
POSTGRES_DB=${POSTGRES_DB:-tymeslot}
PHX_HOST=${PHX_HOST:-localhost}
PORT=${PORT:-4000}
DATABASE_HOST=${DATABASE_HOST:-localhost}
DATABASE_PORT=${DATABASE_PORT:-5432}

# The Postgres cluster lives in a subdirectory of the mounted volume.
# initdb needs to own and chmod 700 its data dir; using a subdirectory means
# the postgres user only touches a directory it creates itself, side-stepping
# hostile mount-root ownership on Docker Desktop, rootless Docker,
# userns-remap, and host bind-mounts.
PG_MOUNT=/var/lib/postgresql/data
PGDATA=$PG_MOUNT/pgdata

# ==================== SECTION 2: Application Secrets ====================
# With no SECRET_KEY_BASE set, a new install gets a random one, and a random data
# encryption key if it has none, generated on its first start and kept on the
# data volume. The container
# can then be removed and started again with the same command: the next one
# reads them back. A value the operator sets always wins and is never written
# here. The release reads the same files (Tymeslot.Infrastructure.PersistedSecrets)
# for a `docker exec` shell, which never sees this script's environment.
SECRET_KEY_FILE=/app/data/.secret_key_base
DATA_KEY_FILE=/app/data/.data_encryption_key

is_blank() {
    [ -z "$(printf '%s' "$1" | tr -d '[:space:]')" ]
}

# Secrets are generated for a new install only. Volumes an earlier container
# has started on (each start leaves the cluster, the tzdata directory and the
# node's cookie behind) hold credentials encrypted under keys that container
# was given, and fresh keys would leave them unreadable without a word.
is_new_install() {
    local marker
    for marker in "$PG_MOUNT/postgresql.conf" "$PGDATA/postgresql.conf" \
        /app/data/tzdata /app/data/.postgres_password /app/data/.erlang.cookie; do
        if [ -e "$marker" ]; then
            return 1
        fi
    done
}

# Writes <bytes> random bytes, Base64-encoded, to <file>. The rename keeps an
# interrupted write from leaving a truncated key that later starts would use.
generate_secret() {
    local name="$1" file="$2" bytes="$3"
    if ! (umask 077 && head -c "$bytes" /dev/urandom | base64 | tr -d '\n' >"$file.new") ||
        ! mv "$file.new" "$file"; then
        echo "✗ ERROR: could not write $file"
        echo "  The data volume must be writable, or set $name yourself."
        exit 1
    fi
    echo "✓ Generated $name ($file)"
}

# Decided before either file is written, so both keys get the same answer.
if is_new_install; then NEW_INSTALL=true; else NEW_INSTALL=false; fi

SECRET_KEY_KEPT=false
if is_blank "${SECRET_KEY_BASE:-}"; then
    if [ ! -s "$SECRET_KEY_FILE" ] && [ "$NEW_INSTALL" = true ]; then
        generate_secret SECRET_KEY_BASE "$SECRET_KEY_FILE" 64
    fi

    if [ ! -s "$SECRET_KEY_FILE" ]; then
        echo "========================================"
        echo "✗ ERROR: SECRET_KEY_BASE is not set!"
        echo "========================================"
        echo ""
        echo "These volumes hold an existing install that was started with its own"
        echo "SECRET_KEY_BASE, and no copy of it is kept here. Start the container with"
        echo "the same value, and the same DATA_ENCRYPTION_KEY if it had one: pass them"
        echo "with -e or --env-file, or put them in the .env file Compose reads."
        echo ""
        echo "If the previous container still exists, this prints them:"
        echo "  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' <container>"
        echo ""
        echo "If they are lost, set a new SECRET_KEY_BASE. Accounts and bookings are kept,"
        echo "but everyone is signed out and integrations have to be reconnected:"
        echo "  openssl rand -base64 64 | tr -d '\\n'"
        echo "========================================"
        exit 1
    fi

    SECRET_KEY_BASE=$(cat "$SECRET_KEY_FILE")
    SECRET_KEY_KEPT=true
fi

echo "✓ SECRET_KEY_BASE is set"

# DATA_ENCRYPTION_KEYS carries every key it needs, so the kept key stays out of
# its way. One is generated only beside a kept SECRET_KEY_BASE: an operator who
# sets their own may run an external database without a lasting data volume,
# where each new container would encrypt under a key the next one does not have.
if is_blank "${DATA_ENCRYPTION_KEY:-}${DATA_ENCRYPTION_KEYS:-}"; then
    if [ ! -s "$DATA_KEY_FILE" ] && [ "$NEW_INSTALL" = true ] && [ "$SECRET_KEY_KEPT" = true ]; then
        generate_secret DATA_ENCRYPTION_KEY "$DATA_KEY_FILE" 48
    fi

    if [ -s "$DATA_KEY_FILE" ]; then
        DATA_ENCRYPTION_KEY=$(cat "$DATA_KEY_FILE")
    fi
fi

# DATA_ENCRYPTION_KEY is recommended but not required, so an install that has
# run without one keeps booting after an upgrade. When unset, credentials at
# rest are encrypted with a key derived from SECRET_KEY_BASE, which means
# rotating SECRET_KEY_BASE would make them undecryptable. Set a dedicated key to
# decouple the two secrets. Once set it MUST stay stable across restarts.
# DATA_ENCRYPTION_KEYS alone is the state after a rotation retired key 1, so
# either variable counts, as in config/runtime.exs.
# Whitespace-only counts as empty, as the keyring trims it.
if is_blank "${DATA_ENCRYPTION_KEY:-}${DATA_ENCRYPTION_KEYS:-}"; then
    echo ""
    echo "⚠ DATA_ENCRYPTION_KEY is not set."
    echo "  Credentials at rest are encrypted with a key derived from SECRET_KEY_BASE,"
    echo "  so rotating SECRET_KEY_BASE would make them undecryptable."
    echo "  Recommended: generate a stable key and add it to your .env —"
    echo "    DATA_ENCRYPTION_KEY=\$(openssl rand -base64 48 | tr -d '\\n')"
    echo "  Then migrate existing rows (see README-Docker.md, 'Data-at-rest encryption')."
else
    echo "✓ Data encryption key set (data-at-rest key decoupled from SECRET_KEY_BASE)"
fi

echo ""
echo "========================================"
echo "Starting Tymeslot (Docker deployment)"
echo "========================================"
echo ""

# ==================== SECTION 2B: Detect Database Configuration ====================
# External mode is selected by either:
#   - DATABASE_URL naming a host other than this container (a full connection
#     string is what most managed providers hand you), or
#   - DATABASE_HOST pointing somewhere other than this container.
# config/runtime.exs reads both; DATABASE_URL wins because Ecto merges
# URL-derived options over the discrete ones.
USING_EXTERNAL_DB=false

# A DATABASE_URL naming localhost keeps the bundled database on images that
# ship one. Earlier releases ignored DATABASE_URL here entirely, so without this
# guard an operator upgrading with a stale variable left over from another
# deployment would find the bundled PostgreSQL silently skipped. Dropping the
# variable makes the app fall back to the discrete POSTGRES_* credentials the
# bundled cluster is actually created with. The slim image ships no server, so
# there a local URL is honoured as given.
if [ -n "${DATABASE_URL:-}" ] && [ "${TYMESLOT_EMBEDDED_DB:-true}" != "false" ]; then
    # Strip the scheme, then any user:password@, then the path, then the port.
    # The bracket rule unwraps an IPv6 literal such as postgres://[::1]:5432/db.
    DATABASE_URL_HOST=$(printf '%s' "$DATABASE_URL" |
        sed -E 's#^[^:]+://##; s#^[^@/]*@##; s#[/?].*$##; s#:[0-9]*$##; s#^\[([^]]*)\]$#\1#')

    case "$DATABASE_URL_HOST" in
        localhost | 127.0.0.1 | ::1)
            echo "⚠ DATABASE_URL points at $DATABASE_URL_HOST, which is this container."
            echo "  Using the bundled PostgreSQL and ignoring DATABASE_URL."
            echo "  For an external database, give DATABASE_URL a remote host or set DATABASE_HOST."
            unset DATABASE_URL
            ;;
    esac
fi

if [ -n "${DATABASE_URL:-}" ]; then
    USING_EXTERNAL_DB=true
    # Redact the credentials before echoing the URL back to the logs.
    REDACTED_URL=$(echo "$DATABASE_URL" | sed -E 's#://[^@/]+@#://***:***@#')
    echo "✓ External database detected via DATABASE_URL: $REDACTED_URL"
    echo "  Skipping embedded PostgreSQL initialization"
elif [ "$DATABASE_HOST" != "localhost" ] && [ "$DATABASE_HOST" != "127.0.0.1" ]; then
    USING_EXTERNAL_DB=true
    echo "✓ External database detected: $DATABASE_HOST:$DATABASE_PORT"
    echo "  Skipping embedded PostgreSQL initialization"
fi

# The slim image ships no PostgreSQL server, so there is nothing to fall back to.
if [ "${TYMESLOT_EMBEDDED_DB:-true}" = "false" ] && [ "$USING_EXTERNAL_DB" = false ]; then
    echo "========================================"
    echo "✗ ERROR: no database configured"
    echo "========================================"
    echo ""
    echo "This image does not bundle a PostgreSQL server. Point it at one:"
    echo ""
    echo "  DATABASE_URL=postgres://user:password@host:5432/tymeslot"
    echo ""
    echo "or set the discrete variables:"
    echo ""
    echo "  DATABASE_HOST=your-db-host"
    echo "  POSTGRES_DB=tymeslot"
    echo "  POSTGRES_USER=tymeslot"
    echo "  POSTGRES_PASSWORD=<password>"
    echo ""
    echo "To use the bundled database instead, pull the default image tag"
    echo "(luka1thb/tymeslot:latest) rather than the slim one."
    echo "========================================"
    exit 1
fi

# ==================== SECTION 2C: Embedded Database Password ====================
# With no POSTGRES_PASSWORD set, the embedded cluster gets a random password
# generated on first boot and kept on the data volume, so no install shares a
# known one. Section 6 sets the role to it on every start, which also moves an
# existing install off the old fixed default. An operator-set password always
# wins. An external database keeps the old `tymeslot` fallback: its password
# is whatever that server was created with.
PG_PASSWORD_FILE=/app/data/.postgres_password
if [ -z "$POSTGRES_PASSWORD" ] && [ "$USING_EXTERNAL_DB" = false ]; then
    if [ -s "$PG_PASSWORD_FILE" ]; then
        POSTGRES_PASSWORD=$(cat "$PG_PASSWORD_FILE")
    else
        POSTGRES_PASSWORD=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 40)
        if ! (umask 077 && printf '%s' "$POSTGRES_PASSWORD" >"$PG_PASSWORD_FILE"); then
            echo "✗ ERROR: could not write $PG_PASSWORD_FILE"
            echo "  The data volume must be writable, or set POSTGRES_PASSWORD yourself."
            exit 1
        fi
        echo "✓ Generated a password for the embedded database ($PG_PASSWORD_FILE)"
    fi
fi
POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-tymeslot}

echo ""

# ==================== SECTION 3: PostgreSQL Database Initialization ====================
# Check if PostgreSQL has already been initialized
# If not, perform first-time initialization and configuration
# SKIP this section if using an external database
if [ "$USING_EXTERNAL_DB" = false ]; then
    # Legacy layout migration: images prior to v0.100.9 stored the cluster
    # directly in $PG_MOUNT. Move that content into the new $PGDATA
    # subdirectory so existing self-hosters upgrade seamlessly.
    if [ -f "$PG_MOUNT/postgresql.conf" ] && [ ! -f "$PGDATA/postgresql.conf" ]; then
        echo "Migrating PostgreSQL data to subdirectory layout..."
        # Clean any half-finished prior migration attempt.
        rm -rf "$PG_MOUNT/.pgdata.migrating"
        mkdir "$PG_MOUNT/.pgdata.migrating"
        find "$PG_MOUNT" -mindepth 1 -maxdepth 1 \
            ! -name pgdata ! -name .pgdata.migrating \
            -exec mv {} "$PG_MOUNT/.pgdata.migrating/" \;
        # An empty pgdata/ may exist from a previous interrupted attempt.
        [ -d "$PGDATA" ] && rmdir "$PGDATA" 2>/dev/null || true
        mv "$PG_MOUNT/.pgdata.migrating" "$PGDATA"
        chown -R postgres:postgres "$PGDATA"
        chmod 700 "$PGDATA"
        echo "✓ Migration complete"
    fi

    if [ ! -f "$PGDATA/postgresql.conf" ]; then
        echo "PostgreSQL not initialized. Running first-time setup..."
        # initdb will chmod 700 its own data directory, so the directory must
        # be owned by postgres before it runs. We create the subdirectory as
        # root (who owns the mount root in every scenario we've seen) and hand
        # ownership to postgres — this works even when the mount root's
        # attributes are not ours to change (Docker Desktop bind-mounts,
        # rootless Docker, userns-remap, SELinux-labelled volumes).
        mkdir -p "$PGDATA"
        chown postgres:postgres "$PGDATA"
        chmod 700 "$PGDATA"
        if su - postgres -c "/usr/lib/postgresql/*/bin/initdb -D $PGDATA"; then
            echo "✓ PostgreSQL initialized successfully"
        else
            echo "✗ ERROR: PostgreSQL initialization failed!"
            exit 1
        fi

        # Configure PostgreSQL for Docker environment
        # Allow remote connections with MD5 password authentication
        echo "host all all 0.0.0.0/0 md5" >> "$PGDATA/pg_hba.conf"
        # Bind to localhost interface
        echo "listen_addresses = 'localhost'" >> "$PGDATA/postgresql.conf"
        # Use default PostgreSQL port
        echo "port = 5432" >> "$PGDATA/postgresql.conf"
        echo "✓ PostgreSQL configuration completed"
    else
        echo "✓ PostgreSQL already initialized"
    fi
fi

# ==================== SECTION 3B: Embedded Database Authentication ====================
# initdb trusts every local connection, so any process in the container could
# connect as any role, the superuser included, and no password was ever
# checked. Socket connections are matched to the OS user instead (peer, which
# keeps this script's `su - postgres -c psql` working), and TCP ones, which
# the app makes, need the role's password. Runs on every start, so a cluster
# created by an earlier release is moved over too.
if [ "$USING_EXTERNAL_DB" = false ]; then
    PG_HBA="$PGDATA/pg_hba.conf"
    if grep -qE '^[[:space:]]*(local|host[a-z]*)[[:space:]](.*[[:space:]])?trust([[:space:]]|$)' "$PG_HBA"; then
        sed -i -E \
            -e '/^[[:space:]]*local[[:space:]]/ s/([[:space:]])trust([[:space:]]|$)/\1peer\2/' \
            -e '/^[[:space:]]*host[a-z]*[[:space:]]/ s/([[:space:]])trust([[:space:]]|$)/\1scram-sha-256\2/' \
            "$PG_HBA"
        chown postgres:postgres "$PG_HBA"
        chmod 600 "$PG_HBA"
        echo "✓ Embedded database now requires a password for TCP connections ($PG_HBA)"
    fi
fi

# ==================== SECTION 4: Start PostgreSQL Service ====================
# Only start embedded PostgreSQL if not using external database
if [ "$USING_EXTERNAL_DB" = false ]; then
    echo "Starting PostgreSQL service..."
    # Remove stale postmaster.pid from an unclean container shutdown.
    # In Docker, no PostgreSQL process survives a container stop, so any
    # existing PID file from a previous run is guaranteed stale.
    if [ -f "$PGDATA/postmaster.pid" ]; then
        echo "  Removing stale postmaster.pid..."
        rm -f "$PGDATA/postmaster.pid"
    fi
    # The socket directory. With a read-only root filesystem it is a tmpfs,
    # which mounts world-writable; give it back to postgres.
    install -d -o postgres -g postgres -m 2775 /run/postgresql
    # Start PostgreSQL daemon and log output to a file
    if su - postgres -c "/usr/lib/postgresql/*/bin/pg_ctl -D $PGDATA -l $PGDATA/logfile start"; then
        echo "✓ PostgreSQL service started"
    else
        echo "✗ ERROR: Failed to start PostgreSQL service!"
        exit 1
    fi

    # ==================== SECTION 5: Wait for PostgreSQL Readiness ====================
    # PostgreSQL needs time to start up; poll until it's ready to accept connections
    echo "Waiting for PostgreSQL to be ready..."
    RETRY_COUNT=0
    MAX_RETRIES=30
    until su - postgres -c "pg_isready -h localhost -p 5432" > /dev/null 2>&1; do
        RETRY_COUNT=$((RETRY_COUNT + 1))
        if [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
            echo "✗ ERROR: PostgreSQL failed to become ready after ${MAX_RETRIES} seconds!"
            echo "Check $PGDATA/logfile for details"
            exit 1
        fi
        echo "  Waiting... ($RETRY_COUNT/$MAX_RETRIES)"
        sleep 1
    done

    echo "✓ PostgreSQL is ready and accepting connections!"
else
    echo "Waiting for external database to be ready..."
    RETRY_COUNT=0
    MAX_RETRIES=30

    # pg_isready needs no credentials to probe reachability, and passing the
    # full URL via -d would leave it — password included — visible in the
    # container's process list for every poll. Probe with host and port only.
    if [ -n "${DATABASE_URL:-}" ]; then
        # Strip the scheme, any user:password@, then the path and query; keep
        # host[:port]. The bracket rule unwraps an IPv6 literal like [::1].
        PG_PROBE_HOSTPORT=$(printf '%s' "$DATABASE_URL" |
            sed -E 's#^[^:]+://##; s#^[^@/]*@##; s#[/?].*$##')
        PG_PROBE_HOST=$(printf '%s' "$PG_PROBE_HOSTPORT" |
            sed -E 's#:[0-9]*$##; s#^\[([^]]*)\]$#\1#')
        PG_PROBE_PORT=$(printf '%s' "$PG_PROBE_HOSTPORT" |
            sed -nE 's#.*:([0-9]+)$#\1#p')
        PG_ISREADY_ARGS="-h $PG_PROBE_HOST -p ${PG_PROBE_PORT:-5432}"
        PG_TARGET="$PG_PROBE_HOST:${PG_PROBE_PORT:-5432}"
    else
        PG_ISREADY_ARGS="-h $DATABASE_HOST -p $DATABASE_PORT"
        PG_TARGET="$DATABASE_HOST:$DATABASE_PORT"
    fi

    # shellcheck disable=SC2086 # deliberate word splitting of the arg string
    until pg_isready $PG_ISREADY_ARGS > /dev/null 2>&1; do
        RETRY_COUNT=$((RETRY_COUNT + 1))
        if [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
            echo "✗ ERROR: External database ($PG_TARGET) failed to respond after ${MAX_RETRIES} seconds!"
            echo "Check your database configuration and that the container can reach it."
            exit 1
        fi
        echo "  Waiting... ($RETRY_COUNT/$MAX_RETRIES)"
        sleep 1
    done

    echo "✓ External database is ready and accepting connections!"
fi

# ==================== SECTION 6: Database and User Setup ====================
# Create database user and database if they don't already exist
# Only needed for embedded PostgreSQL; external databases should be pre-configured
if [ "$USING_EXTERNAL_DB" = false ]; then
    echo "Setting up database user and database..."

    # Create the user, or bring an existing role's password in line with
    # POSTGRES_PASSWORD: CREATE USER leaves an existing role untouched, so
    # without the ALTER a password set in /app/data/.env or rotated with -e
    # would never reach the cluster and the release could not authenticate.
    # The statement reaches psql on stdin, never through the `su -c` command
    # line, so no shell reads the password and `$`, backticks and double
    # quotes in it stay literal. Single quotes are doubled so a quote cannot
    # end the SQL literal early.
    PG_PASSWORD_LITERAL="'${POSTGRES_PASSWORD//\'/\'\'}'"
    run_sql() {
        printf '%s\n' "$1" | su - postgres -c "psql -X -q -v ON_ERROR_STOP=1"
    }
    if run_sql "CREATE USER ${POSTGRES_USER} WITH PASSWORD ${PG_PASSWORD_LITERAL};" 2>/dev/null; then
        echo "✓ Created database user: ${POSTGRES_USER}"
    elif run_sql "ALTER USER ${POSTGRES_USER} WITH PASSWORD ${PG_PASSWORD_LITERAL};" 2>/dev/null; then
        echo "  User '${POSTGRES_USER}' already exists; password set from POSTGRES_PASSWORD (OK)"
    else
        echo "✗ ERROR: Could not create database user '${POSTGRES_USER}' or set its password!"
        echo "Check $PGDATA/logfile for details"
        exit 1
    fi

    # Create database (suppress error if already exists)
    if su - postgres -c "psql -c \"CREATE DATABASE ${POSTGRES_DB} OWNER ${POSTGRES_USER};\"" 2>/dev/null; then
        echo "✓ Created database: ${POSTGRES_DB}"
    else
        echo "  Database '${POSTGRES_DB}' already exists (OK)"
    fi

    # Grant privileges
    su - postgres -c "psql -c \"GRANT ALL PRIVILEGES ON DATABASE ${POSTGRES_DB} TO ${POSTGRES_USER};\"" >/dev/null 2>&1 || true
    echo "✓ Database setup completed"
else
    echo "✓ Using external database (ensure it's pre-configured)"
fi

# ==================== SECTION 7: Application Data Directory Setup ====================
# Create required directories for timezone data and user uploads
echo "Setting up application data directories..."
mkdir -p /app/data/tzdata /app/data/uploads
# Set proper ownership so the 'app' user can write to these directories
chown -R app:app /app/data
echo "✓ Data directories ready"

# ==================== SECTION 8: Log Configuration (Non-Sensitive) ====================
# Display current configuration for debugging purposes
# Intentionally omit SECRET_KEY_BASE and database password for security
echo ""
echo "========================================"
echo "Environment Configuration:"
echo "========================================"
echo "  MIX_ENV: ${MIX_ENV:-not set (will default to prod in release)}"
echo "  DEPLOYMENT_TYPE: ${DEPLOYMENT_TYPE:-docker}"
echo "  PHX_HOST: ${PHX_HOST}"
echo "  PORT: ${PORT}"
if [ "$USING_EXTERNAL_DB" = true ] && [ -n "${DATABASE_URL:-}" ]; then
    # Never print DATABASE_URL itself; it carries the password.
    echo "  Database: EXTERNAL (via DATABASE_URL)"
elif [ "$USING_EXTERNAL_DB" = true ]; then
    echo "  Database: EXTERNAL ($DATABASE_HOST:$DATABASE_PORT)"
else
    echo "  Database: EMBEDDED (localhost:5432)"
    echo "  Database Name: ${POSTGRES_DB}"
    echo "  Database User: ${POSTGRES_USER}"
fi
echo "  Database TLS: ${DATABASE_SSL:-off}"
echo "  EMAIL_ADAPTER: ${EMAIL_ADAPTER:-test}"
echo ""
echo "Security Configuration:"
echo "  SECRET_KEY_BASE: ✓ SET ($(echo -n "$SECRET_KEY_BASE" | wc -c) characters)"
echo ""
echo "Note: OAuth and calendar integrations are"
echo "      configured through the dashboard"
echo "========================================"
echo ""

# ==================== SECTION 9: Database Migrations ====================
# Run Ecto migrations to set up or update the database schema
# Must be run as 'app' user (for proper permissions)
# We export variables to the environment and use 'su -p' to preserve them,
# which prevents secrets from appearing in the process list (ps).
echo "========================================"
echo "Running database migrations..."
echo "========================================"

# Export all required environment variables for the app
export SECRET_KEY_BASE
# Both stay unset on an install that has never had a dedicated key.
export DATA_ENCRYPTION_KEY
export DATA_ENCRYPTION_KEYS
export DEPLOYMENT_TYPE="${DEPLOYMENT_TYPE:-docker}"
export PHX_HOST
export PORT
export POSTGRES_DB
export POSTGRES_USER
export POSTGRES_PASSWORD
# Database connection. DATABASE_HOST/PORT were previously only defaulted at the
# top of this script and never exported, leaving the release to fall back to
# config/runtime.exs's own identical defaults. Export them so the two cannot
# drift apart.
export DATABASE_URL="${DATABASE_URL:-}"
export DATABASE_HOST
export DATABASE_PORT
export DATABASE_SSL="${DATABASE_SSL:-}"
export DATABASE_SSL_CACERT_FILE="${DATABASE_SSL_CACERT_FILE:-}"
# Passed through as they are. The release supplies their defaults
# (Tymeslot.Infrastructure.DockerImageDefaults), so that a command run through
# `docker exec`, which never sees these exports, gets the same ones.
export DATABASE_POOL_SIZE
export EMAIL_ADAPTER
export EMAIL_FROM_NAME
export EMAIL_FROM_ADDRESS
export SMTP_HOST="${SMTP_HOST:-}"
export SMTP_PORT="${SMTP_PORT:-587}"
export SMTP_USERNAME="${SMTP_USERNAME:-}"
export SMTP_PASSWORD="${SMTP_PASSWORD:-}"
export POSTMARK_API_KEY="${POSTMARK_API_KEY:-}"
export GITHUB_CLIENT_ID="${GITHUB_CLIENT_ID:-}"
export GITHUB_CLIENT_SECRET="${GITHUB_CLIENT_SECRET:-}"
export GOOGLE_CLIENT_ID="${GOOGLE_CLIENT_ID:-}"
export GOOGLE_CLIENT_SECRET="${GOOGLE_CLIENT_SECRET:-}"
export WEBHOOK_BASE_URL="${WEBHOOK_BASE_URL:-}"
export ALLOW_PRIVATE_IPS_FOR_CALENDAR="${ALLOW_PRIVATE_IPS_FOR_CALENDAR:-false}"
# Passed through only when the operator set it. Defaulting it to false here
# would make every Docker deployment look like an explicit answer about video,
# which revokes the calendar switch's long-standing cover for it.
export ALLOW_PRIVATE_IPS_FOR_VIDEO
export ALLOW_PRIVATE_IPS_FOR_WEBHOOKS="${ALLOW_PRIVATE_IPS_FOR_WEBHOOKS:-false}"
# Passed through only when the operator set them. A default here would pin
# both sign-in providers off, overriding the admin settings page on every
# Docker deployment.
export ENABLE_GOOGLE_AUTH
export ENABLE_GITHUB_AUTH

if su -p app -c "cd /app && bin/tymeslot eval 'Tymeslot.Release.migrate()'"; then
    echo "========================================"
    echo "✓ Database migrations completed successfully"
    echo "========================================"
else
    echo "========================================"
    echo "✗ ERROR: Database migrations failed!"
    echo "========================================"
    echo "This usually means:"
    echo "  - Database connection failed"
    echo "  - Missing required environment variables"
    echo "  - Migration syntax error"
    echo ""
    echo "Check the error output above for details."
    exit 1
fi

# ==================== SECTION 10: Start Phoenix Web Server ====================
# Start the Phoenix web server in foreground (important for Docker)
# We use 'su -p' to preserve the exported environment variables.
# PHX_SERVER=true enables the web server (vs. just eval mode)
echo ""
echo "========================================"
echo "Starting Tymeslot Phoenix server..."
echo "========================================"
echo "Listening on port ${PORT}. The server keeps running and its logs follow."
echo "It is ready at the 'Running TymeslotWeb.Endpoint' line below; the"
echo "'Access TymeslotWeb.Endpoint at' line after it gives the address links use."
echo "========================================"
echo ""

export PHX_SERVER=true

# Start the server (this runs in foreground and blocks)
# We use exec to replace the shell process with the su process
exec su -p app -c "cd /app && bin/tymeslot start"

# If we reach here, the server has stopped (shouldn't happen in normal operation)
echo ""
echo "========================================"
echo "✗ WARNING: Phoenix server has stopped!"
echo "========================================"
exit 1

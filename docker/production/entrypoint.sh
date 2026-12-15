#!/bin/bash
set -e

APP_DIR="${APP_DIR:-/var/www/aureuserp}"
cd "$APP_DIR"

log() { echo "[aureus-entrypoint] $(date '+%Y-%m-%d %H:%M:%S') $*"; }
error() { echo "[aureus-entrypoint] $(date '+%Y-%m-%d %H:%M:%S') ERROR: $*" >&2; }

DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-3306}"
DB_DATABASE="${DB_DATABASE:-aureus}"
DB_USERNAME="${DB_USERNAME:-aureus}"
DB_PASSWORD="${DB_PASSWORD:-aureus}"

use_internal_mysql() { [[ "$DB_HOST" == "127.0.0.1" || "$DB_HOST" == "localhost" ]]; }

if use_internal_mysql; then
    log "Mode: INTERNAL MySQL"
    export MYSQL_AUTOSTART=true
else
    log "Mode: EXTERNAL MySQL (${DB_HOST}:${DB_PORT})"
    export MYSQL_AUTOSTART=false
fi

sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

set_env() {
    local key="$1" val
    val=$(sed_escape "$2")
    sed -i "s|^${key}=.*|${key}=${val}|" .env
}

# The encryption key must decode to exactly 32 bytes for AES-256-CBC.
# Anything else (empty, "build", a bare hex string, a quoted value) makes the
# application throw "Unsupported cipher or incorrect key length" on every request.
validate_app_key() {
    local key="$1" length

    length=$(php -r '
        $key = $argv[1];
        if (str_starts_with($key, "base64:")) {
            $key = base64_decode(substr($key, 7));
        }
        echo strlen($key);
    ' "$key" 2>/dev/null || echo "invalid")

    [[ "$length" == "32" ]]
}

if [ -n "${APP_KEY:-}" ]; then
    if validate_app_key "$APP_KEY"; then
        set_env APP_KEY "$APP_KEY"
        log "APP_KEY: using the key provided in the environment."
    else
        error "APP_KEY is invalid: it must be a base64 encoded 32 byte key, e.g."
        error "  APP_KEY=base64:$(openssl rand -base64 32)"
        error "Generate one with 'php artisan key:generate --show' and set it as the APP_KEY"
        error "environment variable. Refusing to start with a broken key."
        exit 1
    fi
else
    log "APP_KEY: using the key baked into the image."
fi

log "Applying runtime environment overrides..."
set_env DB_HOST     "$DB_HOST"
set_env DB_PORT     "$DB_PORT"
set_env DB_DATABASE "$DB_DATABASE"
set_env DB_USERNAME "$DB_USERNAME"
set_env DB_PASSWORD "$DB_PASSWORD"

set_env APP_ENV "${APP_ENV:-production}"
set_env APP_DEBUG "${APP_DEBUG:-false}"

[ -n "$APP_URL" ]      && set_env APP_URL      "$APP_URL"
[ -n "$APP_NAME" ]     && set_env APP_NAME     "\"${APP_NAME}\""
[ -n "$APP_LOCALE" ]   && set_env APP_LOCALE   "$APP_LOCALE"
[ -n "$APP_CURRENCY" ] && set_env APP_CURRENCY "$APP_CURRENCY"
[ -n "$APP_TIMEZONE" ] && set_env APP_TIMEZONE "$APP_TIMEZONE"

if ! use_internal_mysql; then
    log "Waiting for external MySQL at ${DB_HOST}:${DB_PORT}..."
    for i in $(seq 1 60); do
        if php -r "try { new PDO('mysql:host=${DB_HOST};port=${DB_PORT}', '${DB_USERNAME}', '${DB_PASSWORD}'); } catch (Throwable \$e) { exit(1); }" 2>/dev/null; then
            log "External MySQL is reachable."
            break
        fi
        if [ "$i" -eq 60 ]; then
            error "cannot reach external MySQL at ${DB_HOST}:${DB_PORT} after 60s."
            exit 1
        fi
        sleep 1
    done
fi

# An external database is never pre-installed: the image only ships a ready to
# use internal MySQL data directory. Detect an empty database and install the
# ERP into it, so a fresh deployment is usable without manual intervention.
#
# Exit codes: 0 = already initialised, 1 = empty, 2 = cannot reach the server.
database_state() {
    php -r '
        try {
            $pdo = new PDO(
                sprintf("mysql:host=%s;port=%s;dbname=%s", $argv[1], $argv[2], $argv[3]),
                $argv[4],
                $argv[5]
            );
            $statement = $pdo->query("SHOW TABLES LIKE \"settings\"");
            exit($statement->fetch() ? 0 : 1);
        } catch (Throwable $e) {
            exit(2);
        }
    ' "$DB_HOST" "$DB_PORT" "$DB_DATABASE" "$DB_USERNAME" "$DB_PASSWORD" 2>/dev/null
}

install_erp() {
    local admin_name="${ADMIN_NAME:-Administrator}"
    local admin_email="${ADMIN_EMAIL:-admin@example.com}"
    local admin_password="${ADMIN_PASSWORD:-}"
    local country="${ADMIN_COUNTRY:-}"
    local currency="${ADMIN_CURRENCY:-}"

    if [ -z "$admin_password" ]; then
        error "the database is empty and no admin account is configured."
        error "set ADMIN_NAME, ADMIN_EMAIL and ADMIN_PASSWORD (at least 8 characters)"
        error "as environment variables and restart the application."
        exit 1
    fi

    if [ "${#admin_password}" -lt 8 ]; then
        error "ADMIN_PASSWORD must be at least 8 characters long."
        exit 1
    fi

    # The image ships the "installed" marker from its build time installation.
    # The external database is empty, so the marker has to go before installing.
    rm -f storage/installed

    local args=(
        --no-interaction
        "--admin-name=${admin_name}"
        "--admin-email=${admin_email}"
        "--admin-password=${admin_password}"
    )

    [ -n "$country" ]  && args+=("--country=${country}")
    [ -n "$currency" ] && args+=("--currency=${currency}")

    log "Empty database detected: installing AureusERP (migrations, seeders, admin user)..."

    # APP_ENV=local bypasses the production guard that blocks the migrations.
    if ! APP_ENV=local php artisan erp:install "${args[@]}"; then
        error "the ERP installation failed. Check the output above."
        exit 1
    fi

    log "AureusERP installation completed."
}

if ! use_internal_mysql; then
    state=2

    for i in $(seq 1 30); do
        # The probe returns its verdict through its exit code, so it must not
        # abort the script: capture the code explicitly.
        state=0
        database_state || state=$?

        [ "$state" != "2" ] && break
        sleep 2
    done

    case "$state" in
        0)
            log "External database is already initialised."
            log "Applying pending migrations..."
            php artisan migrate --force --no-interaction
            ;;
        1)
            install_erp
            ;;
        *)
            error "cannot inspect the external database at ${DB_HOST}:${DB_PORT}."
            error "check DB_HOST, DB_PORT, DB_DATABASE, DB_USERNAME and DB_PASSWORD."
            exit 1
            ;;
    esac
fi

log "Refreshing cached configuration..."

php artisan optimize:clear --no-interaction 2>/dev/null || true

log "Starting services via Supervisor..."

exec "$@"

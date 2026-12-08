#!/usr/bin/env bash
set -euo pipefail

PORT="${PORT:-10000}"

# Sync AI service token between Laravel and Python FastAPI
export AI_SERVICE_URL="${AI_SERVICE_URL:-http://127.0.0.1:8001}"
export AI_SERVICE_TOKEN="${AI_SERVICE_TOKEN:-development-token-secret-123456}"
export SERVICE_TOKEN="${AI_SERVICE_TOKEN}"
export DATA_DIR="${DATA_DIR:-/app/ai-service/data}"
export OCR_LANGS="${OCR_LANGS:-auto}"
export OCR_WORKERS="${OCR_WORKERS:-1}"

# Auto-detect Render external HTTPS URL if APP_URL is not explicitly set
if [ -z "${APP_URL:-}" ] && [ -n "${RENDER_EXTERNAL_URL:-}" ]; then
    export APP_URL="${RENDER_EXTERNAL_URL}"
fi

# Configure Nginx listening port
sed "s/__PORT__/${PORT}/g" /app/docker/nginx.conf.template > /etc/nginx/conf.d/nexora.conf
rm -f /etc/nginx/sites-enabled/default

cd /app/laravel-app

# Ensure .env exists
if [ ! -f .env ]; then
    cp .env.example .env
fi

# Ensure writable runtime directories and symlink
mkdir -p database \
    storage/app/private/documents \
    storage/app/public \
    storage/framework/cache \
    storage/framework/sessions \
    storage/framework/views \
    storage/logs \
    bootstrap/cache \
    /app/ai-service/data

if [ ! -e public/storage ]; then
    php artisan storage:link || true
fi

# Ensure valid APP_KEY (if not passed via platform env, generate a fresh random key)
if [ -z "${APP_KEY:-}" ]; then
    sed -i 's|^APP_KEY=.*|APP_KEY=|' .env
    php artisan key:generate --force
fi

# Ensure SQLite database file exists if using SQLite
if [ "${DB_CONNECTION:-sqlite}" = "sqlite" ]; then
    DB_PATH="${DB_DATABASE:-/app/laravel-app/database/database.sqlite}"
    if [ ! -f "${DB_PATH}" ]; then
        touch "${DB_PATH}"
    fi
fi

# Run migrations and seed only if database has no users yet
php artisan migrate --force
USER_COUNT=$(php artisan tinker --execute="echo \App\Models\User::count();" 2>/dev/null | tr -dc '0-9' || echo "0")
if [ "${USER_COUNT:-0}" = "0" ]; then
    echo "Database has 0 users. Running initial seed..."
    # Start AI service briefly if seeding documents with processing
    /app/ai-service/.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8001 --app-dir /app/ai-service &
    AI_PID=$!
    for i in $(seq 1 30); do
        if curl -sf http://127.0.0.1:8001/health >/dev/null; then
            break
        fi
        sleep 1
    done
    NEXORA_SEED_PROCESS=true php artisan db:seed --force || true
    kill -TERM "${AI_PID}" && wait "${AI_PID}" || true
fi

# Cache configuration and views for production (avoid route:cache due to closure redirect)
php artisan config:clear
php artisan config:cache
php artisan view:cache

chown -R www-data:www-data storage bootstrap/cache database /app/ai-service/data

echo "Starting Nexora services on port ${PORT}..."
exec /usr/bin/supervisord -c /app/docker/supervisord.conf

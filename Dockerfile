FROM php:8.5-fpm-bookworm

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# System packages: Nginx, Supervisor, Python 3, Tesseract OCR (en + bn), Poppler, SQLite
RUN apt-get update && apt-get install -y --no-install-recommends \
    nginx \
    supervisor \
    python3 \
    python3-venv \
    python3-pip \
    tesseract-ocr \
    tesseract-ocr-ben \
    poppler-utils \
    libgl1 \
    libsqlite3-dev \
    libonig-dev \
    unzip \
    git \
    curl \
    ca-certificates \
    && docker-php-ext-install pdo_mysql pdo_sqlite mbstring bcmath pcntl \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

WORKDIR /app

# 1. Python AI Microservice dependencies
COPY ai-service/requirements.txt /app/ai-service/requirements.txt
RUN python3 -m venv /app/ai-service/.venv \
    && /app/ai-service/.venv/bin/pip install --no-cache-dir --upgrade pip \
    && /app/ai-service/.venv/bin/pip install --no-cache-dir -r /app/ai-service/requirements.txt

# 2. Laravel PHP dependencies
COPY laravel-app/composer.json laravel-app/composer.lock /app/laravel-app/
RUN cd /app/laravel-app \
    && composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-scripts

# 3. Copy source code
COPY ai-service /app/ai-service
COPY laravel-app /app/laravel-app
COPY sample-documents /app/sample-documents
COPY docker /app/docker

# PHP-FPM production configuration
COPY docker/php.ini /usr/local/etc/php/conf.d/nexora.ini
COPY docker/www-pool.conf /usr/local/etc/php-fpm.d/zz-nexora.conf

# 4. Pre-build SQLite database and AI vector index with sample documents
RUN cd /app/laravel-app \
    && cp .env.example .env \
    && sed -i 's|^APP_ENV=.*|APP_ENV=production|' .env \
    && sed -i 's|^APP_DEBUG=.*|APP_DEBUG=false|' .env \
    && sed -i 's|^DB_CONNECTION=.*|DB_CONNECTION=sqlite|' .env \
    && sed -i 's|^LOG_STACK=.*|LOG_STACK=single,stderr|' .env \
    && mkdir -p database storage/app/private/documents storage/app/public storage/framework/cache storage/framework/sessions storage/framework/views storage/logs bootstrap/cache /app/ai-service/data \
    && touch database/database.sqlite \
    && php artisan key:generate --force \
    && php artisan package:discover --ansi \
    && php artisan storage:link || true \
    && php artisan migrate --force \
    && ( \
        cd /app/ai-service \
        && DATA_DIR=/app/ai-service/data SERVICE_TOKEN=development-token-secret-123456 OCR_WORKERS=1 /app/ai-service/.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8001 & \
        AI_PID=$!; \
        i=0; while [ "$i" -lt 30 ]; do \
            if curl -sf http://127.0.0.1:8001/health >/dev/null; then break; fi; \
            sleep 1; i=$((i+1)); \
        done; \
        cd /app/laravel-app && NEXORA_SEED_PROCESS=true php artisan db:seed --force; \
        kill -TERM "$AI_PID" && wait "$AI_PID" || true \
    ) \
    && chown -R www-data:www-data /app/laravel-app/storage /app/laravel-app/bootstrap/cache /app/laravel-app/database /app/ai-service/data \
    && chmod +x /app/docker/start.sh

EXPOSE 10000

CMD ["/app/docker/start.sh"]

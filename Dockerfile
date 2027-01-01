# syntax=docker/dockerfile:1
#
# fpmstack: PHP-FPM + nginx on Alpine, one image per PHP branch.
#
#   docker build --build-arg PHP_VERSION=8.4.16 --build-arg ALPINE_VERSION=3.25 .
#
# PHP_VERSION is a full patch version of the official php:*-fpm-alpine image.
# Extension versions are pinned; XDEBUG_VERSION may be empty for PHP branches
# that no Xdebug release supports yet.

ARG PHP_VERSION=8.2.37
ARG ALPINE_VERSION=3.25
ARG COMPOSER_VERSION=2.11.4

FROM composer/composer:${COMPOSER_VERSION}-bin AS composer

# ---------------------------------------------------------------------------
# build: compile PHP extensions, record the shared libraries they need
# ---------------------------------------------------------------------------
FROM php:${PHP_VERSION}-fpm-alpine${ALPINE_VERSION} AS build

ARG REDIS_VERSION=6.4.0
ARG MONGODB_VERSION=2.6.0
ARG XDEBUG_VERSION=3.5.3

RUN apk add --no-cache --virtual .build-deps \
        $PHPIZE_DEPS linux-headers \
        freetype-dev libjpeg-turbo-dev libpng-dev libwebp-dev \
        icu-dev libxslt-dev libxml2-dev libzip-dev \
        postgresql-dev sqlite-dev openssl-dev \
    && docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp \
    && docker-php-ext-install -j"$(nproc)" \
        gd exif intl mysqli pdo_mysql pdo_pgsql pdo_sqlite pgsql soap xsl zip \
    # mbstring is built into the official images up to PHP 8.5, not in 8.6
    && if ! php -m | grep -qix mbstring; then \
         apk add --no-cache oniguruma-dev && docker-php-ext-install -j"$(nproc)" mbstring; \
       fi \
    # PECL extensions built from their release tarballs: PHP 8.6 images no
    # longer ship pecl/PEAR, and this works the same for every branch.
    && build_ext() { \
         mkdir -p /tmp/ext && cd /tmp/ext \
         && curl -fsSL "https://pecl.php.net/get/$1-$2.tgz" | tar -xz \
         && cd "$1-$2" && phpize >/dev/null && ./configure --quiet \
         && make -j"$(nproc)" >/dev/null && make install \
         && cd / && rm -rf /tmp/ext; \
       } \
    && build_ext redis "${REDIS_VERSION}" \
    && build_ext mongodb "${MONGODB_VERSION}" \
    && docker-php-ext-enable redis mongodb \
    && if [ -n "${XDEBUG_VERSION}" ]; then build_ext xdebug "${XDEBUG_VERSION}"; fi \
    # shared libraries the extensions link against, as apk "so:" names
    && scanelf --needed --nobanner --format '%n#p' --recursive /usr/local/lib/php/extensions \
        | tr ',' '\n' | sort -u \
        | awk 'system("[ -e /usr/local/lib/" $1 " ]") == 0 { next } { print "so:" $1 }' \
        > /usr/local/lib/php/extensions/.rundeps

# ---------------------------------------------------------------------------
# runtime
# ---------------------------------------------------------------------------
FROM php:${PHP_VERSION}-fpm-alpine${ALPINE_VERSION}

ARG PHP_VERSION
ARG ALPINE_VERSION
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="fpmstack" \
      org.opencontainers.image.description="PHP-FPM + nginx on Alpine" \
      org.opencontainers.image.source="https://github.com/euredan/fpmstack" \
      org.opencontainers.image.licenses="GPL-3.0-only" \
      org.opencontainers.image.version="${PHP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="docker.io/library/php:${PHP_VERSION}-fpm-alpine${ALPINE_VERSION}"

ENV php_conf=/usr/local/etc/php-fpm.conf \
    fpm_conf=/usr/local/etc/php-fpm.d/www.conf \
    php_vars=/usr/local/etc/php/conf.d/docker-vars.ini \
    LD_PRELOAD=/usr/lib/preloadable_libiconv.so

COPY --from=build /usr/local/lib/php/extensions /usr/local/lib/php/extensions
COPY --from=build /usr/local/etc/php/conf.d /usr/local/etc/php/conf.d
COPY --from=composer /composer /usr/bin/composer

# Runtime packages only; no compilers or -dev packages end up in this image.
# gnu-libiconv: musl iconv lacks //TRANSLIT and friends (upstream #166).
# apk upgrade: frozen PHP branches keep getting Alpine package fixes this way.
RUN apk upgrade --no-cache \
    && apk add --no-cache \
        $(cat /usr/local/lib/php/extensions/.rundeps) \
        nginx nginx-mod-http-lua nginx-mod-devel-kit \
        supervisor bash curl git openssh-client tzdata certbot gnu-libiconv \
    && rm /usr/local/lib/php/extensions/.rundeps \
    && mkdir -p /var/www/app /var/log/supervisor /etc/letsencrypt/webrootauth \
        /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/ssl \
        /etc/nginx/site-snippets \
    && rm -rf /var/www/* && mkdir /var/www/html

COPY conf/supervisord.conf /etc/supervisord.conf
COPY conf/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx-site.conf /etc/nginx/sites-available/default.conf
COPY conf/nginx-site-ssl.conf /etc/nginx/sites-available/default-ssl.conf
RUN ln -s /etc/nginx/sites-available/default.conf /etc/nginx/sites-enabled/default.conf

# PHP: production ini by default (PHP_INI_MODE=development switches at start).
# opcache is loaded by the base image. The php-fpm listen line is commented
# out in current base images, so match it either way, then test the config.
RUN cp /usr/local/etc/php/php.ini-production /usr/local/etc/php/php.ini \
    && { echo "cgi.fix_pathinfo=0"; \
         echo "upload_max_filesize = 100M"; \
         echo "post_max_size = 100M"; \
         echo "variables_order = \"EGPCS\""; \
         echo "memory_limit = 128M"; } > ${php_vars} \
    && sed -i \
        -e "s/;catch_workers_output\s*=\s*yes/catch_workers_output = yes/g" \
        -e "s/pm.max_children = 5/pm.max_children = 4/g" \
        -e "s/pm.start_servers = 2/pm.start_servers = 3/g" \
        -e "s/pm.min_spare_servers = 1/pm.min_spare_servers = 2/g" \
        -e "s/pm.max_spare_servers = 3/pm.max_spare_servers = 4/g" \
        -e "s/;pm.max_requests = 500/pm.max_requests = 200/g" \
        -e "s/user = www-data/user = nginx/g" \
        -e "s/group = www-data/group = nginx/g" \
        -e "s/;listen.mode = 0660/listen.mode = 0666/g" \
        -e "s/;listen.owner = www-data/listen.owner = nginx/g" \
        -e "s/;listen.group = www-data/listen.group = nginx/g" \
        -e "s/^;\{0,1\}listen = 127.0.0.1:9000/listen = \/var\/run\/php-fpm.sock/g" \
        -e "s/^;clear_env = no$/clear_env = no/" \
        ${fpm_conf} \
    && php-fpm -t --fpm-config ${fpm_conf} \
    && nginx -t

COPY scripts/start.sh /start.sh
COPY scripts/pull scripts/push scripts/letsencrypt-setup scripts/letsencrypt-renew /usr/bin/
RUN chmod 755 /start.sh /usr/bin/pull /usr/bin/push /usr/bin/letsencrypt-setup /usr/bin/letsencrypt-renew

COPY src/ /var/www/html/
COPY errors/ /var/www/errors

EXPOSE 443 80
WORKDIR /var/www/html
CMD ["/start.sh"]

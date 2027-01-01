#!/bin/bash
# Smoke tests for an fpmstack image.
#   tests/smoke.sh <image> <php-version> [xdebug: yes|no]
# Runs throwaway containers named fpmstack-smoke-*; needs docker and curl-free host
# (all HTTP checks run inside the container).
set -uo pipefail

IMAGE=${1:?image}
PHP_VERSION=${2:?php version}
XDEBUG=${3:-yes}
FAILS=0
C=fpmstack-smoke-$$

ok()   { echo "ok   $*"; }
bad()  { echo "FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
in_c()  { docker exec "$C" sh -c "$1"; }
cleanup() { docker rm -f "$C" "$C-x" >/dev/null 2>&1; }
trap cleanup EXIT

run() { docker run --rm --entrypoint sh "$IMAGE" -c "$1"; }

# --- static -----------------------------------------------------------------
check "php version $PHP_VERSION" \
  [ "$(run 'php -r "echo PHP_VERSION;"')" = "$PHP_VERSION" ]
modules=$(run 'php -m 2>&1')
for m in curl exif gd intl mbstring mongodb mysqli openssl pdo_mysql pdo_pgsql \
         pdo_sqlite pgsql redis soap sodium xsl zip "Zend OPcache"; do
  check "module $m" grep -qix "$m" <<<"$modules"
done
check "php -m without warnings" bash -c '! grep -qi -E "warning|already loaded" <<<"$0"' "$modules"
check "xdebug off by default" bash -c '! grep -qix xdebug <<<"$0"' "$modules"
check "php-fpm -t" run 'php-fpm -t --fpm-config /usr/local/etc/php-fpm.d/www.conf 2>/dev/null'
check "nginx -t"   run 'nginx -t 2>/dev/null'
check "composer"   run 'composer --version >/dev/null 2>&1'
check "production php.ini" [ "$(run 'php -r "echo ini_get(\"display_errors\");"')" = "" ]
check "no compilers" bash -c '! docker run --rm --entrypoint sh "$0" -c "command -v gcc cc make" >/dev/null' "$IMAGE"

# --- runtime ----------------------------------------------------------------
docker create --name "$C" -e WRITABLE_PATHS="uploads ../etc" \
  -e GIT_PERSONAL_TOKEN=smoke-secret -e TZ=Asia/Nicosia "$IMAGE" >/dev/null
tmp=$(mktemp -d)
mkdir -p "$tmp/conf/nginx/snippets"
echo 'location = /snippet-test { return 418; }' > "$tmp/conf/nginx/snippets/t.conf"
cat > "$tmp/t.php" <<'PHP'
<?php
echo getenv('GIT_PERSONAL_TOKEN') ? 'TOKEN' : 'notoken', ' ', date_default_timezone_get(), ' ', ini_get('expose_php') ? 'expose' : 'noexpose';
PHP
docker cp "$tmp/." "$C:/var/www/html/" && rm -rf "$tmp"
docker start "$C" >/dev/null

wait_up() {
  for _ in $(seq 1 30); do
    [ "$(in_c 'curl -s -o /dev/null -w %{http_code} http://localhost/' 2>/dev/null)" = 200 ] && return 0
    sleep 1
  done
  docker logs "$C" 2>&1 | tail -20
  return 1
}
check "starts, / is 200" wait_up
check "token hidden, TZ, expose_php off" \
  [ "$(in_c 'curl -s http://localhost/t.php')" = "notoken Asia/Nicosia noexpose" ]
check "nginx snippet" [ "$(in_c 'curl -s -o /dev/null -w %{http_code} http://localhost/snippet-test')" = 418 ]
check "WRITABLE_PATHS: code root-owned" [ "$(in_c 'stat -c %U /var/www/html/index.php')" = root ]
check "WRITABLE_PATHS: uploads nginx-owned" [ "$(in_c 'stat -c %U /var/www/html/uploads')" = nginx ]
check "WRITABLE_PATHS: code not writable by nginx" bash -c '! docker exec "$0" su -s /bin/sh nginx -c "touch /var/www/html/x" 2>/dev/null' "$C"
check "WRITABLE_PATHS: unsafe path rejected" bash -c 'docker logs "$0" 2>&1 | grep -q "skipping unsafe path"' "$C"
check "git safe.directory" in_c 'git config --global --get-all safe.directory | grep -qx /var/www/html'
check "token in credential store" in_c 'test -s /root/.git-credentials && [ "$(stat -c %a /root/.git-credentials)" = 600 ]'

docker restart "$C" >/dev/null; sleep 2
check "restart, / is 200" wait_up
check "restart: safe.directory not duplicated" [ "$(in_c 'git config --global --get-all safe.directory | wc -l')" = 1 ]
check "restart: runtime ini not growing" [ "$(in_c 'wc -l < /usr/local/etc/php/conf.d/zz-runtime.ini')" = 3 ]

if [ "$XDEBUG" = yes ]; then
  docker run -d --name "$C-x" -e ENABLE_XDEBUG=1 "$IMAGE" >/dev/null
  sleep 6
  check "ENABLE_XDEBUG=1 loads xdebug" bash -c 'docker exec "$0" php -m 2>/dev/null | grep -qx Xdebug' "$C-x"
  check "ENABLE_XDEBUG=1 site still 200" [ "$(docker exec "$C-x" curl -s -o /dev/null -w %{http_code} http://localhost/)" = 200 ]
fi

echo "---"
[ "$FAILS" = 0 ] && echo "all smoke tests passed" || { echo "$FAILS smoke test(s) failed"; exit 1; }

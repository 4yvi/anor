#!/usr/bin/env bash
# Runs the MySQL tests against throwaway MariaDB and MySQL servers in Docker, listening on localhost only.
# Needs a running Docker. The containers are removed afterwards.
set -euo pipefail

cd "$(dirname "$0")/.."
PREFIX="dbclient-test-$$"
# Native images: an emulated server crashes, and DOCKER_DEFAULT_PLATFORM may ask for one.
PLATFORM="linux/$([ "$(uname -m)" = x86_64 ] && echo amd64 || echo arm64)"
DONE=0
# The system bash can leave with status 0 after an error, so success is stated explicitly.
cleanup() {
    docker rm -f "$PREFIX-mariadb" "$PREFIX-mysql" >/dev/null 2>&1 || true
    [ "$DONE" = 1 ] || exit 1
}
trap cleanup EXIT

# $1 name, $2 image, $3 client program, $4 variable prefix of the image, the rest: extra accounts as SQL.
run() {
    local name="$PREFIX-$1" image=$2 client=$3 prefix=$4
    shift 4
    docker run -d --platform "$PLATFORM" --name "$name" -p 127.0.0.1::3306 \
        -e "${prefix}_ROOT_PASSWORD=root pass" -e "${prefix}_DATABASE=shop" \
        -e "${prefix}_USER=tester" -e "${prefix}_PASSWORD=secret pass" "$image" --max-allowed-packet=64M >/dev/null
    echo "Waiting for ${image}..."
    # The first start runs a temporary server without networking, so ask over TCP.
    for _ in $(seq 1 90); do
        docker exec -e "MYSQL_PWD=root pass" "$name" "$client" -h127.0.0.1 -uroot -e 'SELECT 1' >/dev/null 2>&1 && break
        sleep 2
    done
    for sql in "$@"; do
        docker exec -e "MYSQL_PWD=root pass" "$name" "$client" -h127.0.0.1 -uroot -e "$sql"
    done
}

port() { docker port "$PREFIX-$1" 3306/tcp | head -1 | sed 's/.*://'; }

# MariaDB signs in with mysql_native_password.
run mariadb mariadb:11.4 mariadb MARIADB
DBCLIENT_MYSQL_PORT=$(port mariadb) swift test --filter MySQLTests "$@"

# MySQL 8 signs in with caching_sha2_password; a fresh account for the path without TLS.
run mysql mysql:8.4 mysql MYSQL \
    "CREATE USER 'fresh'@'%' IDENTIFIED BY 'secret pass'; GRANT SELECT ON shop.* TO 'fresh'@'%'"
DBCLIENT_MYSQL_PORT=$(port mysql) DBCLIENT_MYSQL_USERS=fresh,tester swift test --filter MySQLTests "$@"
DONE=1

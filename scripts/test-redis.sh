#!/usr/bin/env bash
# Runs the Redis tests against a throwaway server in Docker, with and without TLS, on localhost only.
# Needs a running Docker and openssl. The container is removed afterwards.
set -euo pipefail

cd "$(dirname "$0")/.."
NAME="dbclient-test-$$-redis"
IMAGE="redis:7.4"
PLATFORM="linux/$([ "$(uname -m)" = x86_64 ] && echo amd64 || echo arm64)"
TMP="$(mktemp -d)"
DONE=0
# The system bash can leave with status 0 after an error, so success is stated explicitly.
cleanup() {
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    rm -rf "$TMP"
    [ "$DONE" = 1 ] || exit 1
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -keyout "$TMP/server.key" -out "$TMP/server.crt" >/dev/null 2>&1
# Readable by the server, which runs as another user inside the container.
chmod 755 "$TMP"
chmod 644 "$TMP/server.key"

docker create --platform "$PLATFORM" --name "$NAME" -p 127.0.0.1::6379 -p 127.0.0.1::6380 "$IMAGE" \
    redis-server --requirepass "secret pass" --tls-port 6380 --tls-cert-file /tls/server.crt \
    --tls-key-file /tls/server.key --tls-auth-clients no >/dev/null
docker cp "$TMP/." "$NAME:/tls"
docker start "$NAME" >/dev/null

port() { docker port "$NAME" "$1/tcp" | head -1 | sed 's/.*://'; }
echo "Waiting for ${IMAGE}..."
for _ in $(seq 1 60); do
    docker exec "$NAME" redis-cli -a "secret pass" --no-auth-warning ping >/dev/null 2>&1 && break
    sleep 1
done

DBCLIENT_REDIS_PORT=$(port 6379) DBCLIENT_REDIS_TLS_PORT=$(port 6380) swift test --filter Redis "$@"
DONE=1

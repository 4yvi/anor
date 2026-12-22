#!/usr/bin/env bash
# Runs the MongoDB tests against throwaway servers in Docker, without and with TLS, on localhost only.
# Needs a running Docker and openssl. The containers are removed afterwards.
set -euo pipefail

cd "$(dirname "$0")/.."
NAME="dbclient-test-$$-mongo"
IMAGE="mongo:7.0"
PLATFORM="linux/$([ "$(uname -m)" = x86_64 ] && echo amd64 || echo arm64)"
TMP="$(mktemp -d)"
DONE=0
# The system bash can leave with status 0 after an error, so success is stated explicitly.
cleanup() {
    docker rm -f "$NAME" "$NAME-tls" >/dev/null 2>&1 || true
    rm -rf "$TMP"
    [ "$DONE" = 1 ] || exit 1
}
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -keyout "$TMP/server.key" -out "$TMP/server.crt" >/dev/null 2>&1
cat "$TMP/server.key" "$TMP/server.crt" > "$TMP/server.pem"
# Readable by the server, which runs as another user inside the container.
chmod 755 "$TMP"
chmod 644 "$TMP/server.pem" "$TMP/server.crt"

start() {
    local name="$1"
    shift
    docker create --platform "$PLATFORM" --name "$name" -p 127.0.0.1::27017 \
        -e MONGO_INITDB_ROOT_USERNAME=root -e "MONGO_INITDB_ROOT_PASSWORD=secret,= pass" "$IMAGE" "$@" >/dev/null
    docker cp "$TMP/." "$name:/tls"
    docker start "$name" >/dev/null
}
start "$NAME"
start "$NAME-tls" --tlsMode requireTLS --tlsCertificateKeyFile /tls/server.pem --tlsCAFile /tls/server.crt \
    --tlsAllowConnectionsWithoutCertificates

port() { docker port "$1" 27017/tcp | head -1 | sed 's/.*://'; }
echo "Waiting for ${IMAGE}..."
for name in "$NAME" "$NAME-tls"; do
    # The image restarts the server once after creating the account.
    for _ in $(seq 1 90); do
        docker logs "$name" 2>&1 | grep -q 'MongoDB init process complete' && break
        sleep 1
    done
done
sleep 4

DBCLIENT_MONGO_PORT=$(port "$NAME") DBCLIENT_MONGO_TLS_PORT=$(port "$NAME-tls") swift test --filter Mongo "$@"
DONE=1

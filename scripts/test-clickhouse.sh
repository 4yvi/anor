#!/usr/bin/env bash
# Runs the ClickHouse tests against a throwaway server in Docker, over HTTP and HTTPS, on localhost only.
# Needs a running Docker and openssl. The container is removed afterwards.
set -euo pipefail

cd "$(dirname "$0")/.."
NAME="dbclient-test-$$-clickhouse"
IMAGE="clickhouse/clickhouse-server:25.8"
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
chmod 644 "$TMP/server.key"
cat > "$TMP/tls.xml" <<CONFIG
<clickhouse>
    <https_port>8443</https_port>
    <openSSL><server>
        <certificateFile>/etc/clickhouse-server/server.crt</certificateFile>
        <privateKeyFile>/etc/clickhouse-server/server.key</privateKeyFile>
        <verificationMode>none</verificationMode>
    </server></openSSL>
</clickhouse>
CONFIG

docker create --platform "$PLATFORM" --name "$NAME" -p 127.0.0.1::8123 -p 127.0.0.1::8443 \
    -e CLICKHOUSE_DB=shop -e CLICKHOUSE_USER=tester -e "CLICKHOUSE_PASSWORD=secret pass" "$IMAGE" >/dev/null
docker cp "$TMP/server.crt" "$NAME:/etc/clickhouse-server/server.crt"
docker cp "$TMP/server.key" "$NAME:/etc/clickhouse-server/server.key"
docker cp "$TMP/tls.xml" "$NAME:/etc/clickhouse-server/config.d/tls.xml"
docker start "$NAME" >/dev/null

port() { docker port "$NAME" "$1/tcp" | head -1 | sed 's/.*://'; }
echo "Waiting for ${IMAGE}..."
for _ in $(seq 1 90); do
    curl -sf "http://127.0.0.1:$(port 8123)/ping" >/dev/null 2>&1 && break
    sleep 2
done

DBCLIENT_CH_PORT=$(port 8123) DBCLIENT_CH_TLS_PORT=$(port 8443) swift test --filter ClickHouse "$@"
DONE=1

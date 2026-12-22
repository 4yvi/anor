#!/usr/bin/env bash
# Runs all tests against a throwaway PostgreSQL (SCRAM and TLS) and an unprivileged sshd on localhost.
# Needs `initdb`, `pg_ctl` and `openssl` in PATH. Nothing outside a temporary directory is touched.
set -euo pipefail

cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
PG_PORT=$((20000 + RANDOM % 20000))
SSH_PORT=$((PG_PORT + 1))
SSHD_PID=""
cleanup() {
    pg_ctl -D "$TMP/data" -m immediate stop >/dev/null 2>&1 || true
    [ -n "$SSHD_PID" ] && kill "$SSHD_PID" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

printf 'secret pass' > "$TMP/password"
initdb -D "$TMP/data" -U tester --pwfile="$TMP/password" --auth=scram-sha-256 -E UTF8 >/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -keyout "$TMP/data/server.key" -out "$TMP/data/server.crt" >/dev/null 2>&1
chmod 600 "$TMP/data/server.key"
pg_ctl -D "$TMP/data" -l "$TMP/postgres.log" -w \
    -o "-p $PG_PORT -c listen_addresses=127.0.0.1 -c ssl=on -c unix_socket_directories=''" start >/dev/null

ssh-keygen -q -t ed25519 -N '' -f "$TMP/host_key"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/user_key"
ssh-keygen -q -t ed25519 -N 'open sesame' -f "$TMP/locked_key"
cat "$TMP/user_key.pub" "$TMP/locked_key.pub" > "$TMP/authorized"
cat > "$TMP/sshd_config" <<CONFIG
Port $SSH_PORT
ListenAddress 127.0.0.1
HostKey $TMP/host_key
AuthorizedKeysFile $TMP/authorized
PasswordAuthentication no
StrictModes no
UsePAM no
PidFile $TMP/sshd.pid
CONFIG
/usr/sbin/sshd -D -f "$TMP/sshd_config" -E "$TMP/sshd.log" &
SSHD_PID=$!
cat > "$TMP/ssh_config" <<CONFIG
Host tunnel
    HostName 127.0.0.1
    Port $SSH_PORT
    User $(id -un)
    IdentityFile $TMP/user_key
    IdentitiesOnly yes
    StrictHostKeyChecking no
    UserKnownHostsFile $TMP/known_hosts
CONFIG
sleep 1

DBCLIENT_PG_PORT=$PG_PORT DBCLIENT_SSH_CONFIG="$TMP/ssh_config" \
    DBCLIENT_SSH_PORT=$SSH_PORT DBCLIENT_SSH_KEYS="$TMP" swift test "$@"

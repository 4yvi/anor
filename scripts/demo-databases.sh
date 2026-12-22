#!/usr/bin/env bash
# Starts one database of every kind, filled with an invented bookshop, to try the app on.
# Usage: scripts/demo-databases.sh [up|down]
# Needs a running Docker and the sqlite3 command. Ports listen on this Mac only; every password is "demo".
set -euo pipefail

PREFIX="dbclient-demo"
SQLITE_FILE="$HOME/dbclient-demo/bookshop.db"
PLATFORM="linux/$([ "$(uname -m)" = x86_64 ] && echo amd64 || echo arm64)"

down() {
    for name in postgres mariadb clickhouse redis mongo; do
        docker rm -f -v "$PREFIX-$name" >/dev/null 2>&1 || true
    done
    rm -f "$SQLITE_FILE"
}

if [ "${1:-up}" = down ]; then
    down
    echo "Removed."
    exit 0
fi

DONE=0
# The system bash can leave with status 0 after an error, so success is stated explicitly.
trap '[ "$DONE" = 1 ] || { echo "Failed." >&2; exit 1; }' EXIT
down

run() {
    local name="$1"
    shift
    docker run -d --platform "$PLATFORM" --name "$PREFIX-$name" "$@" >/dev/null
}

wait_for() {
    local name="$1"
    shift
    echo "Waiting for $name..."
    for _ in $(seq 1 90); do
        docker exec "$PREFIX-$name" "$@" >/dev/null 2>&1 && return
        sleep 1
    done
    echo "$name did not start." >&2
    exit 1
}

run postgres -p 127.0.0.1:15432:5432 -e POSTGRES_USER=demo -e POSTGRES_PASSWORD=demo -e POSTGRES_DB=shop postgres:17
run mariadb -p 127.0.0.1:13306:3306 -e MARIADB_USER=demo -e MARIADB_PASSWORD=demo -e MARIADB_DATABASE=shop \
    -e MARIADB_ROOT_PASSWORD=demo mariadb:11.4
run clickhouse -p 127.0.0.1:18123:8123 -e CLICKHOUSE_USER=demo -e CLICKHOUSE_PASSWORD=demo -e CLICKHOUSE_DB=shop \
    clickhouse/clickhouse-server:25.8
run redis -p 127.0.0.1:16379:6379 redis:7.4 redis-server --requirepass demo
run mongo -p 127.0.0.1:17017:27017 -e MONGO_INITDB_ROOT_USERNAME=demo -e MONGO_INITDB_ROOT_PASSWORD=demo mongo:7.0

# Over TCP: while an image sets itself up, its server only listens on a socket.
wait_for postgres pg_isready -h 127.0.0.1 -U demo -d shop
wait_for mariadb mariadb -h127.0.0.1 -udemo -pdemo shop -e 'SELECT 1'
wait_for clickhouse clickhouse-client --user demo --password demo -q 'SELECT 1'
wait_for redis redis-cli -a demo --no-auth-warning ping
for _ in $(seq 1 90); do
    docker logs "$PREFIX-mongo" 2>&1 | grep -q 'MongoDB init process complete' && break
    sleep 1
done
wait_for mongo mongosh --quiet -u demo -p demo --authenticationDatabase admin --eval 'db.adminCommand({ping: 1})'

echo "Filling PostgreSQL..."
docker exec -i "$PREFIX-postgres" psql -q -v ON_ERROR_STOP=1 -U demo -d shop <<'SQL'
CREATE TABLE authors (id int PRIMARY KEY, name text NOT NULL, country text);
CREATE TABLE books (id int PRIMARY KEY, author_id int NOT NULL REFERENCES authors, title text NOT NULL,
                    year int, price numeric(8,2), in_stock boolean NOT NULL DEFAULT true);
CREATE TABLE customers (id int PRIMARY KEY, name text NOT NULL, email text UNIQUE, joined date);
CREATE TABLE orders (id int PRIMARY KEY, customer_id int NOT NULL REFERENCES customers,
                     status text NOT NULL, created_at timestamptz NOT NULL);
CREATE TABLE order_items (order_id int REFERENCES orders, book_id int REFERENCES books,
                          quantity int NOT NULL, PRIMARY KEY (order_id, book_id));
CREATE TABLE reviews (id int PRIMARY KEY, book_id int NOT NULL REFERENCES books, stars int, body text);
INSERT INTO authors SELECT i, 'Author ' || i, (ARRAY['US','PL','JP','FR','BR'])[1 + i % 5]
    FROM generate_series(1, 120) i;
INSERT INTO books SELECT i, 1 + i % 120,
    (ARRAY['Quiet','Northern','Paper','Glass','Distant','Second'])[1 + i % 6] || ' '
    || (ARRAY['Harbour','Orchard','Letters','Season','Atlas','Garden','Signal'])[1 + i % 7] || ' ' || i,
    1950 + i % 75, round((7 + (i * 13) % 40 + 0.99)::numeric, 2), i % 9 <> 0 FROM generate_series(1, 2000) i;
INSERT INTO customers SELECT i, 'Reader ' || i, 'reader' || i || '@example.com', date '2024-01-01' + i % 700
    FROM generate_series(1, 3000) i;
INSERT INTO orders SELECT i, 1 + (i * 7) % 3000, (ARRAY['new','paid','shipped','cancelled'])[1 + i % 4],
    timestamptz '2026-01-01' + i * interval '17 minutes' FROM generate_series(1, 20000) i;
INSERT INTO order_items SELECT i, 1 + (i * 11 + j * 101) % 2000, 1 + (i + j) % 3
    FROM generate_series(1, 20000) i, generate_series(1, 2) j;
INSERT INTO reviews SELECT i, 1 + (i * 3) % 2000, 1 + i % 5,
    (ARRAY['Loved it','A slow start','Would read again','Not for me',NULL])[1 + i % 5]
    FROM generate_series(1, 6000) i;
CREATE INDEX ON books (author_id);
CREATE INDEX ON orders (customer_id);
CREATE VIEW paid_orders AS SELECT * FROM orders WHERE status = 'paid';
ANALYZE;
SQL

echo "Filling MariaDB..."
docker exec -i "$PREFIX-mariadb" mariadb -udemo -pdemo shop <<'SQL'
CREATE TABLE authors (id int PRIMARY KEY, name varchar(80) NOT NULL, country char(2));
CREATE TABLE books (id int PRIMARY KEY, author_id int NOT NULL, title varchar(120) NOT NULL, year int,
                    price decimal(8,2), in_stock boolean NOT NULL DEFAULT true,
                    FOREIGN KEY (author_id) REFERENCES authors (id));
CREATE TABLE orders (id int PRIMARY KEY, book_id int NOT NULL, status varchar(12) NOT NULL, created_at datetime,
                     FOREIGN KEY (book_id) REFERENCES books (id));
INSERT INTO authors SELECT seq, CONCAT('Author ', seq), ELT(1 + seq % 5, 'US', 'PL', 'JP', 'FR', 'BR')
    FROM seq_1_to_120;
INSERT INTO books SELECT seq, 1 + seq % 120, CONCAT('Book ', seq), 1950 + seq % 75, 7.99 + (seq * 13) % 40,
    seq % 9 <> 0 FROM seq_1_to_2000;
INSERT INTO orders SELECT seq, 1 + (seq * 7) % 2000, ELT(1 + seq % 4, 'new', 'paid', 'shipped', 'cancelled'),
    TIMESTAMP '2026-01-01 00:00:00' + INTERVAL seq * 17 MINUTE FROM seq_1_to_10000;
ANALYZE TABLE authors, books, orders;
SQL

echo "Filling ClickHouse..."
docker exec -i "$PREFIX-clickhouse" clickhouse-client --user demo --password demo -d shop -n <<'SQL'
CREATE TABLE events (id UInt64, at DateTime, user_id UInt32, kind LowCardinality(String), path String,
                     ms Nullable(UInt32)) ENGINE = MergeTree ORDER BY (at, id);
CREATE TABLE users (id UInt32, name String, country LowCardinality(String)) ENGINE = MergeTree ORDER BY id;
INSERT INTO events SELECT number, toDateTime('2026-01-01 00:00:00') + number * 11, number % 3000,
    ['view','click','buy','search'][1 + number % 4], concat('/books/', toString(number % 2000)),
    if(number % 9 = 0, NULL, 20 + number % 400) FROM numbers(500000);
INSERT INTO users SELECT number, concat('Reader ', toString(number)), ['US','PL','JP'][1 + number % 3]
    FROM numbers(3000);
SQL

echo "Filling Redis..."
{
    for i in $(seq 1 300); do echo "SET session:$i '{\"reader\": $i, \"device\": \"mac\"}' EX 86400"; done
    for i in $(seq 1 60); do echo "HSET cart:$i book 'Quiet Harbour $i' quantity $((1 + i % 3)) price $((9 + i % 20)).90"; done
    for i in $(seq 1 15); do echo "RPUSH queue:mail:$i welcome receipt reminder"; done
    for i in $(seq 1 10); do echo "SADD tags:book:$i classic fantasy new"; done
    echo "ZADD top:books 41 'Glass Atlas' 28 'Paper Garden' 19 'Second Signal'"
    echo "XADD log:events '*' kind view book 12"
    echo "SET visits 10482"
} | docker exec -i "$PREFIX-redis" redis-cli -a demo --no-auth-warning >/dev/null

echo "Filling MongoDB..."
docker exec "$PREFIX-mongo" mongosh --quiet -u demo -p demo --authenticationDatabase admin shop --eval '
const words = ["Quiet", "Northern", "Paper", "Glass", "Distant", "Second"];
db.books.insertMany(Array.from({length: 500}, (_, i) => ({
  _id: i + 1, title: words[i % 6] + " Harbour " + (i + 1), year: 1950 + i % 75, price: 7.99 + (i * 13) % 40,
  tags: i % 2 ? ["classic"] : ["fantasy", "new"], author: {name: "Author " + (i % 40), country: i % 3 ? "US" : "PL"},
  added: new Date(Date.UTC(2026, 0, 1 + i % 300)), inStock: i % 9 != 0})));
db.readers.insertMany(Array.from({length: 2000}, (_, i) => ({name: "Reader " + i, email: "reader" + i + "@example.com"})));
db.reviews.insertMany(Array.from({length: 800}, (_, i) => ({book: 1 + i % 500, stars: 1 + i % 5, text: i % 4 ? "Loved it" : null})));
db.books.createIndex({title: 1});' >/dev/null

echo "Filling SQLite..."
mkdir -p "$(dirname "$SQLITE_FILE")"
sqlite3 "$SQLITE_FILE" <<'SQL'
CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE books (id INTEGER PRIMARY KEY, author_id INTEGER NOT NULL REFERENCES authors, title TEXT, price REAL);
CREATE TABLE reviews (id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL REFERENCES books, stars INTEGER, body TEXT);
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100)
    INSERT INTO authors SELECT i, 'Author ' || i FROM n;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1500)
    INSERT INTO books SELECT i, 1 + i % 100, 'Book ' || i, 7.99 + (i * 13) % 40 FROM n;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 4000)
    INSERT INTO reviews SELECT i, 1 + (i * 3) % 1500, 1 + i % 5, 'Review ' || i FROM n;
SQL

DONE=1
cat <<EOF2

Ready. Password everywhere: demo. Choose "Connect directly" and Encryption "Off".

  PostgreSQL   localhost:15432  database shop  user demo
  MariaDB      localhost:13306  database shop  user demo
  ClickHouse   localhost:18123  database shop  user demo
  Redis        localhost:16379  database 0     user empty
  MongoDB      localhost:17017  database shop  user demo
  SQLite       $SQLITE_FILE

Remove everything: scripts/demo-databases.sh down
EOF2

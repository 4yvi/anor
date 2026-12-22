# Contributing

Thanks for helping! Bug reports, ideas and pull requests are welcome.

## Setup

Requires macOS 26+ and Xcode 26+.

```sh
swift build
swift test
scripts/test-postgres.sh   # also tests PostgreSQL and SSH; needs initdb, pg_ctl and openssl in PATH
scripts/test-mysql.sh      # MariaDB and MySQL, in Docker
scripts/test-clickhouse.sh # ClickHouse over HTTP and HTTPS, in Docker
scripts/test-redis.sh      # Redis with and without TLS, in Docker
scripts/test-mongodb.sh    # MongoDB with and without TLS, in Docker
scripts/demo-databases.sh  # every database with invented data, to try the app by hand
```

The script starts a throwaway PostgreSQL and an unprivileged `sshd` in a temporary directory.

## Guidelines

- Drivers, models and export live in `Sources/DBCore`, without UI code, and are covered by tests in `Tests/DBCoreTests`.
- New databases go behind `DatabaseDriver`, see [docs/adding-a-driver.md](docs/adding-a-driver.md).
- Connections are read-only by default. Never write to a database without an explicit user action.
- Never log passwords, query results or connection details. Use only invented data in tests and screenshots.
- Follow [Conventional Commits](https://www.conventionalcommits.org/) and update `CHANGELOG.md` under *Unreleased*.

By contributing you agree that your contributions are licensed under the MIT License.

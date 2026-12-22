# Adding a database driver

1. Implement `DatabaseDriver` (`tables()`, `rows(of:limit:)`, `query(_:limit:)`) in `Sources/DBCore`. Honour `limit`, set `isTruncated`, and stop the request when the task is cancelled.
2. Open read-only unless the user turned writes on.
3. Add the engine to `Engine` (if missing), its console language to `ConsoleLanguage`, its icon and tint to `Theme.swift`.
4. Enable it in `AddDatabaseSheet` and create the driver in `AppModel`.
5. Test against a throwaway server, as `scripts/test-postgres.sh` does.

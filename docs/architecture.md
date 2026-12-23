# Architecture

Two targets: `DBCore` (no UI) and `DBClient` (SwiftUI). The app is called Anor; targets, the bundle identifier and the data folder keep the first name.

## DBCore

- `DatabaseDriver` is the common interface: list tables, read rows, run a query.
- `SQLiteDriver` uses the system SQLite library.
- `RemoteSQLiteDriver` runs `sqlite3` on a server over `ssh`, one process per request, read-only.
- `Postgres/` is a small client of the wire protocol 3.0 on SwiftNIO. It uses the simple query flow, so that every value arrives as text.
- `SSHTunnel` forwards a local port with the system `ssh`.

## DBClient

- `AppModel` holds saved connections and one driver per open connection.
- The data grid (`NSTableView`) and the console editor (`NSTextView`) are AppKit views.
- Saved connections are in `~/Library/Application Support/DBClient/connections.json`; passwords are in the Keychain.

## Launch flags

`--demo` shows invented data without touching your connections. `--add [engine [ssh|direct]]` opens the "Add database" screen.

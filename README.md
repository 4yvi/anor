![Anor: SQLite, PostgreSQL, MySQL, ClickHouse, Redis and MongoDB in one window, with an SSH tunnel, a relationship diagram, search, cell editing with SQL review and a console with autocomplete](docs/screenshots/hero.gif)

<a href="https://4yvi.ru/videos/anor-en.mp4"><img src="docs/watch.svg" width="222" height="76" alt="Watch the video"></a>

<img src="docs/icon.png" width="128" alt="">

# Anor

[![CI](https://github.com/4yvi/anor/actions/workflows/ci.yml/badge.svg)](https://github.com/4yvi/anor/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A free native database client for macOS, written in SwiftUI with Liquid Glass. English | [Русский](README.ru.md)

> Early development. SQLite, PostgreSQL, MySQL, MariaDB, ClickHouse, Redis and MongoDB work today, cells can be edited in tables with a primary key. The PostgreSQL and MySQL protocol and authentication code is our own and has not had an independent security review.

![Database overview](docs/screenshots/database.png)

## Features

- **SQLite**: a file on your Mac, or a file on a server read live over SSH.
- **PostgreSQL**: directly or through an SSH tunnel, SCRAM-SHA-256, TLS with certificate verification.
- **MySQL and MariaDB**: directly or through an SSH tunnel, `caching_sha2_password` and `mysql_native_password`, TLS with certificate verification. Editing needs a transactional engine such as InnoDB: MyISAM cannot undo a failed save.
- **ClickHouse**: over HTTP or HTTPS, directly or through an SSH tunnel. Browsing, DDL, sizes and the console; rows are not editable. Read-only sends `readonly=2`, which stops everyday writes but not every one (`CREATE … SETTINGS readonly = 0` gets through), so use an account with limited rights.
- **Redis** (and Valkey-compatible servers): keys grouped by the part before the first colon, with type, TTL, size and a preview; select a key to see all of it. The console runs commands; with writes off only commands known to read are sent. Directly, over TLS or through an SSH tunnel.
- **MongoDB**: collections with counts and sizes, documents as rows, the whole document beside the grid. The console takes `mongosh` statements (`db.books.find({…}).sort({…})`, `aggregate`, `insertOne`, `updateMany` and others, not JavaScript); with writes off only reading ones run. One server, directly, over TLS or through an SSH tunnel; `mongodb+srv` addresses and replica set discovery are not supported. Tested with MongoDB 7.0, sign-in by `SCRAM-SHA-256`.
- Step-by-step "Add database" screen.
- Overview of tables with row counts and sizes, and a diagram of relationships by foreign keys.
- Console with syntax highlighting and a short cheat sheet.
- Cell editing with the SQL shown before it runs, in one transaction.
- Export to CSV and JSON.
- Connections are read-only until you turn writes on; production connections are labelled PROD. This protects against accidents, not against intent: in PostgreSQL, MySQL and ClickHouse a statement in the console can switch it off. Where that matters, use an account that may only read.
- “Encrypt, do not verify” does not check who answers, so someone on the network path can pose as the server and obtain the password. Prefer “Encrypt and verify” or an SSH tunnel.
- An SSH tunnel protects the way to the SSH server. If the database is on another machine behind it, turn TLS on as well.
- Table view: tabs, pages, sorting, search in data with filtering, adding and deleting rows with a review of the SQL, DDL, export to CSV, JSON and SQL `INSERT`.
- Autocomplete in the SQL console: keywords, tables, columns and aliases. Esc asks for suggestions, ↑↓ choose, ⇥ or ↩ insert.
- Passwords are kept in the Keychain. No accounts, no analytics.

| Add a database | Relationships | Console |
| --- | --- | --- |
| ![Choose the database](docs/screenshots/add-type.png) | ![Diagram](docs/screenshots/diagram.png) | ![Console](docs/screenshots/editor.png) |

| Table | Search in data |
| --- | --- |
| ![Table](docs/screenshots/table.png) | ![Search](docs/screenshots/search.png) |

| Autocomplete | DDL |
| --- | --- |
| ![Autocomplete](docs/screenshots/completion.png) | ![DDL](docs/screenshots/ddl.png) |

| Edit cells | Review the SQL |
| --- | --- |
| ![Edit](docs/screenshots/editing.png) | ![Review](docs/screenshots/review.png) |

Screenshots use invented demo data (`--demo`).

## Install

Requires macOS 26 or later on Apple silicon. Download the `.dmg` from [Releases](https://github.com/4yvi/anor/releases/latest) and drag the app to Applications, or build from source (below).

The app is ad-hoc signed (no paid Apple Developer ID). If macOS blocks a downloaded build, run:

```sh
xattr -dr com.apple.quarantine /Applications/Anor.app
```

## Servers over SSH

The app uses the system `ssh`. Address, port, user, key file and its passphrase (or the account password) are set in the app; `~/.ssh/config` and the ssh agent work too, but nothing has to be edited by hand.

For SQLite on a server, queries run there with `sqlite3` (3.37 or newer). Nothing is copied or installed, and the database is opened read-only.

## Build

Requires Xcode 26 or later.

```sh
swift build
swift test
scripts/package.sh      # dist/Anor.app, .dmg, .zip
```

See [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/architecture.md](docs/architecture.md).

## Author

<img src="docs/author.gif" width="113" align="left" alt="">

Anor is made by **Alexey Trofimov**.

[4yvi.ru](https://4yvi.ru) · [Other projects](https://github.com/4yvi?tab=repositories) · [Report a bug](https://github.com/4yvi/anor/issues)

<br clear="left">

## License

[MIT](LICENSE). Third-party components: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

# Changelog

All notable changes are documented here. Format: [Keep a Changelog](https://keepachangelog.com/), versioning: [SemVer](https://semver.org/).

## [Unreleased]

## [0.2.2] - 2026-12-28

### Added
- About window with the version, the author and links to the source code and bug reports.

### Fixed
- ⌘W in the console closes the selected tab; after opening several tabs it could close another one or do nothing.

## [0.2.1] - 2026-12-23

### Fixed
- Double-clicking the top edge of the window zooms it, and dragging it moves the window.

## [0.2.0] - 2026-12-23

### Changed
- The app is now called Anor. Saved connections and passwords are kept.

## [0.1.0] - 2026-12-23

### Added
- Clear look: the window is smoked Liquid Glass that shows the desktop through; panels, tabs and buttons are black.
- SQLite files: table overview, data grid, console, CSV and JSON export.
- Relationship diagram built from foreign keys.
- PostgreSQL with SCRAM-SHA-256 and TLS, directly or through an SSH tunnel. Passwords in the Keychain.
- Step-by-step "Add database" screen.
- SQLite on a server, read live over SSH.
- SSH address, port, user, key file and passphrase or password are set in the app.
- Sidebar filter by database type.
- The status dot shows only the connection state; production databases are labelled PROD.
- Cell editing in tables with a primary key: review the SQL, then apply it in one transaction.
- Tables already read are cached: switching between databases is instant, Refresh reads them again.
- Skeleton placeholders instead of spinners while loading.
- Table search on the database screen, shared with the sidebar.
- Glassmorphism app icon, drawn by `scripts/make-icon.swift`.
- Console tabs (⌘T, ⌘W), each with its own text and result. The result is now above the input.
- The console is a tab of the database screen; point at a database in the sidebar to open it. New tab colours. The sidebar lists the consoles of the current database.
- Autocomplete in the SQL console: keywords, tables, columns and aliases.
- Table view: pages, sorting by a header click, row numbers, and search in the loaded rows with highlighting and filtering.
- Add and delete rows, revert them, and apply everything in one transaction. Unsaved changes survive leaving the table.
- Open tables as tabs, the DDL of a table, and export as SQL `INSERT` statements.
- Grid lines in both directions; text is centred in its row, so the selection no longer looks shifted.
- Opening the search in a table puts the cursor in its field.
- The tables on the database overview sort by name, rows, columns or size.
- Data and index sizes are shown apart, with their total; SQLite totals now include indexes.
- MySQL and MariaDB: browsing, editing, DDL, sizes and the console, directly or over SSH.
- ClickHouse: browsing, DDL, sizes and the console over HTTP or HTTPS, directly or over SSH.
- Redis: key groups, a value view for the selected key, and the console, directly, over TLS or over SSH.
- MongoDB: collections, documents, a view of the selected document and a `mongosh`-style console, directly, over TLS or over SSH.
- Console hints and suggested words depend on the database: PostgreSQL, MySQL, SQLite and ClickHouse each have their own.
- Security: MySQL refuses data sent in clear before encryption starts; PostgreSQL refuses a server that skips its proof; with a chosen SSH key its passphrase is never offered as a password; MongoDB refuses a sign-in challenge that is too weak.

import Foundation
import Testing
@testable import DBCore

@Test func scramMatchesTheStandardExample() throws {
    // RFC 7677, section 3.
    var scram = Scram(password: "pencil", user: "user", nonce: "rOprNGfwEbeRWgbNEkqO")
    #expect(scram.clientFirst == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
    let final = try scram.clientFinal(serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,"
        + "s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
    #expect(final.hasSuffix(",p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="))
    try scram.verify(serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
    #expect(throws: DatabaseError.self) { try scram.verify(serverFinal: "v=wrong") }
}

/// Set by `scripts/test-postgres.sh`, which starts a throwaway server and sshd.
private let environment = ProcessInfo.processInfo.environment
private let hasServer = environment["DBCLIENT_PG_PORT"] != nil

private func settings(tls: TLSMode = .off, ssh: String = "") -> ServerSettings {
    ServerSettings(host: "127.0.0.1", port: Int(environment["DBCLIENT_PG_PORT"] ?? "") ?? 0, database: "postgres",
                   user: "tester", tls: tls, sshHost: ssh)
}

private func driver(writable: Bool = false, tls: TLSMode = .off) -> PostgresDriver {
    PostgresDriver(settings: settings(tls: tls), password: "secret pass", writable: writable)
}

@Suite(.enabled(if: hasServer), .serialized, .timeLimit(.minutes(1)))
struct PostgresServerTests {
    @Test func signsInAndReadsValuesAsText() async throws {
        let result = try await driver().query("SELECT 1 AS n, NULL::text AS e, 'x' AS t, true AS b, 1.50 AS d",
                                              limit: 10)
        #expect(result.rows == [["1", nil, "x", "t", "1.50"]])
        #expect(result.columns.map(\.type) == ["integer", "text", "", "boolean", "numeric"]
            || result.columns.map(\.type) == ["integer", "text", "text", "boolean", "numeric"])
    }

    @Test func worksOverTLSAndRefusesAnUnknownCertificate() async throws {
        let secure = driver(tls: .required)
        let result = try await secure.query("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()", limit: 1)
        #expect(result.rows == [["t"]])
        await #expect(throws: (any Error).self) { try await driver(tls: .verified).connect() }
    }

    @Test func reportsWrongPassword() async throws {
        let wrong = PostgresDriver(settings: settings(), password: "no")
        await #expect(throws: DatabaseError.self) { try await wrong.connect() }
    }

    @Test func readOnlyByDefaultAndTruncates() async throws {
        let writer = driver(writable: true)
        _ = try await writer.query("""
            DROP SCHEMA IF EXISTS shop CASCADE; DROP TABLE IF EXISTS "Odd ""name";
            CREATE TABLE "Odd ""name" (id int PRIMARY KEY);
            CREATE SCHEMA shop;
            CREATE TABLE shop.item (id int PRIMARY KEY, owner int REFERENCES "Odd ""name");
            INSERT INTO "Odd ""name" SELECT generate_series(1, 30);
            """, limit: 0)
        let changed = try await writer.query("UPDATE \"Odd \"\"name\" SET id = id WHERE id < 4", limit: 0)
        #expect(changed.changedRows == 3)

        let reader = driver()
        await #expect(throws: DatabaseError.self) {
            _ = try await reader.query("DELETE FROM shop.item", limit: 1)
        }
        // The connection stays usable after an error.
        let tables = try await reader.tables()
        #expect(tables.map(\.name) == ["Odd \"name", "shop.item"])
        #expect(tables[0].rowCount == 30)
        #expect(tables[0].columns == [Column("id", "integer", primaryKey: true)])
        #expect(tables[1].foreignKeys == [ForeignKey(column: "owner", referencedTable: "Odd \"name",
                                                     referencedColumn: "id")])
        let data = try await reader.rows(of: tables[0], limit: 10)
        #expect(data.rows.count == 10)
        #expect(data.isTruncated)
    }

    @Test func appliesEditsInOneTransaction() async throws {
        let writer = driver(writable: true)
        _ = try await writer.query("""
            DROP TABLE IF EXISTS edited;
            CREATE TABLE edited (id int PRIMARY KEY, note text, flag boolean, path text);
            INSERT INTO edited VALUES (1, 'one', true, NULL), (2, 'two', false, NULL);
            """, limit: 0)
        let table = try #require(try await writer.tables().first { $0.name == "edited" })
        let data = try await writer.rows(of: table, limit: 10)
        let path = #"C:\new 'quoted' \x"#
        let statements = try TableEdit.statements(
            table: table, result: data, edits: [CellRef(row: 0, column: 1): String?.none,
                                                CellRef(row: 0, column: 2): "f",
                                                CellRef(row: 1, column: 3): path], engine: .postgres)
        try await writer.apply(statements)
        var changes = TableChanges(loaded: data.rows.count)
        changes.delete([1])
        let row = changes.addRow()
        changes.edits[CellRef(row: row, column: 0)] = "2"
        changes.edits[CellRef(row: row, column: 1)] = "two"
        changes.edits[CellRef(row: row, column: 2)] = "f"
        changes.edits[CellRef(row: row, column: 3)] = path
        try await writer.apply(try TableEdit.statements(table: table, result: data, changes: changes,
                                                        engine: .postgres))
        let read = "SELECT note, flag, path FROM edited ORDER BY id"
        #expect(try await writer.query(read, limit: 10).rows == [[nil, "f", nil], ["two", "f", path]])

        // The second statement fails, so the first one must not stay.
        for bad in ["UPDATE edited SET note = 'y' WHERE id = 99;", "UPDATE edited SET id = 'abc' WHERE id = 2;"] {
            await #expect(throws: DatabaseError.self) {
                try await writer.apply(["UPDATE edited SET note = 'x' WHERE id = 1;", bad])
            }
        }
        #expect(try await writer.query(read, limit: 10).rows.first == [nil, "f", nil])
        await #expect(throws: DatabaseError.self) { try await driver().apply(statements) }
    }

    @Test func rebuildsTheTableDefinition() async throws {
        let writer = driver(writable: true)
        _ = try await writer.query("""
            DROP TABLE IF EXISTS defined;
            CREATE TABLE defined (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text NOT NULL DEFAULT 'x');
            CREATE INDEX defined_name ON defined (name);
            """, limit: 0)
        let table = try #require(try await writer.tables().first { $0.name == "defined" })
        let script = try await writer.definition(of: table)
        #expect(script.contains("id integer GENERATED ALWAYS AS IDENTITY NOT NULL"))
        #expect(script.contains("name text DEFAULT 'x'::text NOT NULL"))
        #expect(script.contains("PRIMARY KEY (id)"))
        #expect(script.contains("CREATE INDEX defined_name ON public.defined"))
        // The script runs as it is.
        _ = try await writer.query("DROP TABLE defined;" + script, limit: 0)
    }

    @Test func cancellingStopsARunningQuery() async throws {
        let slow = driver()
        try await slow.connect()
        let task = Task { try await slow.query("SELECT pg_sleep(30)", limit: 1) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(try await slow.query("SELECT 2", limit: 1).rows == [["2"]])
    }

    @Test(.enabled(if: environment["DBCLIENT_SSH_CONFIG"] != nil))
    func connectsThroughAnSSHTunnel() async throws {
        let tunneled = PostgresDriver(settings: settings(ssh: "tunnel"), password: "secret pass",
                                      login: SSHLogin(configFile: environment["DBCLIENT_SSH_CONFIG"]))
        #expect(try await tunneled.query("SELECT 3", limit: 1).rows == [["3"]])
        await tunneled.close()
        let broken = PostgresDriver(settings: settings(ssh: "nobody@127.0.0.1:1"), password: "",
                                    login: SSHLogin(configFile: environment["DBCLIENT_SSH_CONFIG"]))
        await #expect(throws: DatabaseError.self) { try await broken.connect() }
    }
}

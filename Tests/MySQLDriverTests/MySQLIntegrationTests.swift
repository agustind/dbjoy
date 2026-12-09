import DBCore
import Foundation
@testable import MySQLDriver
import Testing

/// Runs against a MySQL 8+ server, in a database it creates (dbjoy_mysql_test).
/// Enable with DBJOY_TEST_MYSQL=1; DBJOY_TEST_MYSQL_PORT (default 3306), DBJOY_TEST_MYSQL_USER (root)
/// and DBJOY_TEST_MYSQL_PASSWORD (none) point it at the server.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DBJOY_TEST_MYSQL"] != nil), .serialized)
struct MySQLIntegrationTests {
    static let env = ProcessInfo.processInfo.environment
    static let database = "dbjoy_mysql_test"
    let config = ConnectionConfig(
        name: "test", kind: .mysql, host: "127.0.0.1", port: Int(env["DBJOY_TEST_MYSQL_PORT"] ?? "") ?? 3306,
        user: env["DBJOY_TEST_MYSQL_USER"] ?? "root", database: database, sslMode: .prefer)

    func connect(_ config: ConnectionConfig? = nil, database: String? = nil) async throws -> any DatabaseConnection {
        try await MySQLDriver().connect(config ?? self.config, password: Self.env["DBJOY_TEST_MYSQL_PASSWORD"], database: database)
    }

    /// A fresh copy of the fixture database.
    func fixture() async throws -> any DatabaseConnection {
        let admin = try await connect(database: "mysql")
        let result = await admin.execute("""
            DROP DATABASE IF EXISTS \(Self.database);
            CREATE DATABASE \(Self.database);
            USE \(Self.database);
            CREATE TABLE orgs (id INT PRIMARY KEY, name VARCHAR(50) NOT NULL UNIQUE);
            CREATE TABLE users (
              id INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'Row id',
              org_id INT NULL,
              name VARCHAR(100) NOT NULL DEFAULT 'anon',
              status ENUM('new', 'it''s', 'done') NOT NULL DEFAULT 'new',
              token CHAR(36) NOT NULL DEFAULT (uuid()),
              name_length INT AS (CHAR_LENGTH(name)) STORED,
              flags BIT(4) NULL,
              raw VARBINARY(8) NULL,
              updated_at TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
              PRIMARY KEY (id),
              KEY users_name_prefix (name(10), status),
              CONSTRAINT users_org FOREIGN KEY (org_id) REFERENCES orgs (id) ON DELETE CASCADE,
              CONSTRAINT users_name_check CHECK (name <> '')
            ) COMMENT 'People';
            CREATE VIEW user_names AS SELECT id, name FROM users;
            CREATE FUNCTION twice(n INT) RETURNS INT DETERMINISTIC RETURN n * 2;
            CREATE PROCEDURE add_to(IN n INT, OUT total INT, INOUT acc INT)
            BEGIN
              SET total = n + 1;
              SET acc = acc + n;
            END;
            INSERT INTO orgs VALUES (1, 'Acme'), (2, 'Initech');
            INSERT INTO users (org_id, name, status, flags, raw)
              VALUES (1, 'Ada', 'new', b'1010', 0x00FF), (1, '50% off_now', 'done', NULL, NULL),
                     (2, 'back\\\\slash', 'it''s', NULL, NULL), (NULL, 'Zed', 'new', NULL, NULL),
                     (2, 'Eve', 'done', NULL, NULL);
            """, maxRows: 10)
        await admin.close()
        if let error = result.error { throw error }
        return try await connect()
    }

    @Test func badPasswordAsksForThePassword() async {
        do {
            _ = try await MySQLDriver().connect(config, password: "wrong-password", database: nil)
            Issue.record("connected with a wrong password")
        } catch {
            // WorkspaceModel asks for the password when the message mentions it.
            #expect(error.localizedDescription.localizedCaseInsensitiveContains("password"))
        }
    }

    @Test func introspection() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        #expect(db.databaseName == Self.database)
        #expect(try await db.listDatabases().contains(Self.database))
        #expect(try await db.listSchemas() == [Self.database])

        let objects = try await db.listObjects(schema: Self.database)
        let kinds = Dictionary(objects.map { ($0.name, $0.kind) }, uniquingKeysWith: { a, _ in a })
        #expect(kinds == ["orgs": .table, "users": .table, "user_names": .view, "twice": .function, "add_to": .procedure])
        #expect(objects.first { $0.name == "users" }?.comment == "People")

        let users = ObjectRef(schema: Self.database, name: "users", kind: .table)
        let structure = try await db.structure(of: users)
        let columns = Dictionary(structure.columns.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(structure.primaryKey == ["id"])
        #expect(columns["id"]?.isIdentity == true && columns["id"]?.isGenerated == false)
        #expect(columns["id"]?.defaultValue == "AUTO_INCREMENT")
        #expect(columns["id"]?.comment == "Row id")
        #expect(columns["name"]?.defaultValue == "'anon'")
        #expect(columns["status"]?.allowedValues == ["new", "it's", "done"])
        #expect(columns["token"]?.defaultValue == "(uuid())")
        #expect(columns["name_length"]?.isGenerated == true)
        #expect(columns["updated_at"]?.defaultValue == "CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP")
        #expect(structure.comment == "People")
        #expect(structure.indexes.map(\.name) == ["PRIMARY", "users_name_prefix", "users_org"])
        #expect(structure.indexes[1].definition
                == "CREATE INDEX `users_name_prefix` ON `dbjoy_mysql_test`.`users` (`name`(10), `status`) USING BTREE")
        let constraints = Dictionary(structure.constraints.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(constraints["users_org"]?.definition
                == "FOREIGN KEY (`org_id`) REFERENCES `dbjoy_mysql_test`.`orgs` (`id`) ON UPDATE NO ACTION ON DELETE CASCADE")
        #expect(constraints["users_name_check"]?.type == .check)

        let relations = try await db.relations(of: users)
        #expect(relations.outgoing.map(\.name) == ["users_org"])
        #expect(relations.dependents.map(\.object.name) == ["user_names"])
        let orgs = try await db.relations(of: ObjectRef(schema: Self.database, name: "orgs", kind: .table))
        #expect(orgs.incoming.map(\.table.name) == ["users"])

        let view = try await db.definition(of: ObjectRef(schema: Self.database, name: "user_names", kind: .view))
        #expect(view.hasPrefix("CREATE ") && view.contains("VIEW `user_names`"))
        let procedure = try await db.definition(of: ObjectRef(schema: Self.database, name: "add_to", kind: .procedure))
        #expect(SQLSplitter.split(procedure).count == 1)
        #expect(try await db.columnsByTable(schema: Self.database)["user_names"]?.map(\.name) == ["id", "name"])
    }

    @Test func valuesAndScripts() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let result = await db.execute("""
            SELECT name, flags, raw, name_length FROM users ORDER BY id LIMIT 3;
            UPDATE users SET name = name WHERE id = 1;
            SELECT * FROM missing_table;
            SELECT 'never runs';
            """, maxRows: 2)
        #expect(result.results.count == 2)
        let rows = result.results[0]
        #expect(rows.truncated)
        #expect(rows.rows == [["Ada", "10", "0x00FF", "3"], ["50% off_now", nil, nil, "11"]])
        #expect(rows.columns.map(\.category) == [.text, .number, .binary, .number])
        // Rows matched, not rows changed, so edit guards hold when a value stays the same.
        #expect(result.results[1].rowsAffected == 1)
        #expect(result.error?.message.contains("missing_table") == true)
        #expect(result.error?.sqlState == "42S02")
        #expect(result.transactionStatus == .idle)

        // Statements run in order; the transaction stays open across calls.
        let begun = await db.execute("START TRANSACTION; DELETE FROM users WHERE id = 4", maxRows: 10)
        #expect(begun.transactionStatus == .inTransaction)
        #expect(await db.transactionStatus() == .inTransaction)
        _ = await db.execute("ROLLBACK", maxRows: 1)
        #expect(try await db.query("SELECT COUNT(*) FROM users").rows == [["5"]])
    }

    @Test func browsingAndEditing() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let users = ObjectRef(schema: Self.database, name: "users", kind: .table)
        let columns = ["id", "name", "status"]

        // Filter values with LIKE wildcards and backslashes match literally.
        for (value, expected) in [("50%", ["50% off_now"]), ("f_n", ["50% off_now"]), (#"k\s"#, [#"back\slash"#]), ("ADA", ["Ada"])] {
            let request = RowRequest(filters: [RowFilter(column: "name", op: .contains, value: value)], columns: columns)
            #expect(try await db.fetchRows(of: users, request: request).rows.map { $0[2] } == expected, "contains \(value)")
            #expect(try await db.rowCount(of: users, request: request) == RowCount(value: expected.count, isEstimate: false))
        }
        let anyColumn = RowRequest(filters: [RowFilter(column: nil, op: .equals, value: "done")],
                                   sort: [SortKey(column: "name", ascending: false)], limit: 1, offset: 1, columns: columns)
        #expect(try await db.fetchRows(of: users, request: anyColumn).rows.map { $0[2] } == ["50% off_now"])

        // Staged edits, including text with a backslash and quote, applied with row-count guards.
        let d = db.dialect
        try await db.executeInTransaction([
            TransactionStatement(d.statement(for: .update(key: [ColumnValue("id", .value("1"))],
                                                          values: [ColumnValue("name", .value(#"O'Hara \ "x""#))]), in: users), expectedRows: 1),
            TransactionStatement(d.statement(for: .insert(values: [ColumnValue("id", .defaultValue)]), in: users), expectedRows: 1),
            TransactionStatement(d.statement(for: .delete(key: [ColumnValue("id", .value("4"))]), in: users), expectedRows: 1),
        ])
        #expect(try await db.query("SELECT name FROM users WHERE id = 1").rows == [[#"O'Hara \ "x""#]])
        #expect(try await db.query("SELECT name, status FROM users WHERE id = 6").rows == [["anon", "new"]])

        // A failed guard rolls everything back.
        await #expect(throws: DatabaseError.self) {
            try await db.executeInTransaction([
                TransactionStatement("DELETE FROM users WHERE id = 2", expectedRows: 1),
                TransactionStatement("DELETE FROM users WHERE id = 999", expectedRows: 1),
            ])
        }
        #expect(try await db.query("SELECT COUNT(*) FROM users WHERE id = 2").rows == [["1"]])

        // Literals read the same with NO_BACKSLASH_ESCAPES.
        _ = try await db.query("SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES')")
        try await db.executeInTransaction([TransactionStatement(
            d.statement(for: .update(key: [ColumnValue("id", .value("1"))], values: [ColumnValue("name", .value(#"a\b"#))]), in: users),
            expectedRows: 1)])
        #expect(try await db.query("SELECT name FROM users WHERE id = 1").rows == [[#"a\b"#]])
    }

    @Test func alteringAColumnKeepsAutoIncrementAndOnUpdate() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let users = ObjectRef(schema: Self.database, name: "users", kind: .table)
        let before = try await db.structure(of: users).columns.map(ColumnDefinition.init)
        var after = before
        after[0].comment = "Identifier"
        after[after.count - 1].dataType = "datetime"
        if let index = after.firstIndex(where: { $0.name == "name" }) { after[index].defaultValue = "nobody" }
        after.append(ColumnDefinition(name: "created_on", dataType: "date", defaultValue: "CURRENT_DATE"))
        let statements = db.dialect.statements(for: TableSchemaChange(table: users, original: before, columns: after))
        for statement in statements { _ = try await db.query(statement) }

        let columns = Dictionary(try await db.structure(of: users).columns.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(columns["id"]?.isIdentity == true)
        #expect(columns["id"]?.comment == "Identifier")
        #expect(columns["updated_at"]?.dataType == "datetime")
        #expect(columns["updated_at"]?.defaultValue == "CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP")
        #expect(columns["name"]?.defaultValue == "'nobody'")
        #expect(columns["created_on"]?.defaultValue == "(curdate())")
    }

    @Test func routines() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let procedure = ObjectRef(schema: Self.database, name: "add_to", kind: .procedure)
        let parameters = try await db.parameters(of: procedure)
        #expect(parameters.map(\.mode) == [.in, .out, .inOut])
        let call = await db.execute(db.dialect.callStatement(for: procedure, parameters: parameters,
                                                             arguments: [.value("5"), .value("10")]), maxRows: 10)
        #expect(call.error == nil)
        #expect(call.results.last?.rows == [["6", "15"]])

        let function = ObjectRef(schema: Self.database, name: "twice", kind: .function)
        let result = await db.execute(db.dialect.callStatement(for: function, parameters: try await db.parameters(of: function),
                                                               arguments: [.value("21")]), maxRows: 1)
        #expect(result.results.first?.rows == [["42"]])
        await #expect(throws: DatabaseError.self) {
            _ = try await db.parameters(of: ObjectRef(schema: Self.database, name: "gone", kind: .function))
        }
    }

    @Test func readOnlyGuards() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let d = db.dialect
        try await db.run(d.beginReadOnlyStatements, orElse: d.endReadOnlyStatements)
        let blocked = await db.execute("CREATE TABLE sneaky (a INT); DELETE FROM users", maxRows: 1)
        #expect(blocked.error?.sqlState == "25006")
        for statement in d.endReadOnlyStatements { _ = await db.execute(statement, maxRows: 1) }
        #expect(await db.execute("DELETE FROM users WHERE id = 5", maxRows: 1).error == nil)

        var readOnly = config
        readOnly.readOnly = true
        let guarded = try await connect(readOnly)
        defer { Task { await guarded.close() } }
        #expect(await guarded.execute("DROP TABLE orgs", maxRows: 1).error?.sqlState == "25006")
        // The assistant's read-only queries put the session back the way they found it: still read-only.
        try await guarded.run(d.beginReadOnlyStatements, orElse: d.endReadOnlyStatements)
        for statement in d.endReadOnlyStatements { _ = await guarded.execute(statement, maxRows: 1) }
        #expect(await guarded.execute("DELETE FROM users", maxRows: 1).error?.sqlState == "25006")
    }

    @Test func streamsRowsInBatchesFromOneSnapshot() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let refs = [ObjectRef(schema: Self.database, name: "users", kind: .table),
                    ObjectRef(schema: Self.database, name: "orgs", kind: .table)]
        let events = EventLog()
        try await db.streamRows(of: refs, batchSize: 2) { event in
            switch event {
            case .begin(let ref, let columns): await events.add("begin \(ref.name) \(columns.count)")
            case .rows(let ref, let rows): await events.add("rows \(ref.name) \(rows.count)")
            case .end(let ref, let count): await events.add("end \(ref.name) \(count)")
            }
        }
        #expect(await events.lines == ["begin users 9", "rows users 2", "rows users 2", "rows users 1", "end users 5",
                                       "begin orgs 2", "rows orgs 2", "end orgs 2"])
        #expect(await db.transactionStatus() == .idle)
        #expect(try await db.query("SELECT 1").rows == [["1"]])
    }

    @Test func cancelStopsTheRunningStatement() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let start = Date()
        Task {
            try await Task.sleep(for: .milliseconds(500))
            db.cancel()
        }
        _ = await db.execute("SELECT SLEEP(20)", maxRows: 1)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(try await db.query("SELECT 2").rows == [["2"]])
    }

    @Test func reconnectsAfterTheServerDropsTheConnection() async throws {
        let db = try await fixture()
        defer { Task { await db.close() } }
        let id = try await db.query("SELECT CONNECTION_ID()").rows[0][0] ?? ""
        let admin = try await connect()
        _ = try await admin.query("KILL \(id)")
        await admin.close()
        _ = try? await db.query("SELECT 1")
        #expect(try await db.query("SELECT DATABASE()").rows == [[Self.database]])
    }

    @Test func picksAUserDatabaseWhenNoneIsGiven() async throws {
        _ = try await fixture()
        var config = config
        config.database = ""
        let db = try await connect(config)
        defer { Task { await db.close() } }
        #expect(!["", "information_schema", "mysql", "performance_schema", "sys"].contains(db.databaseName))
        #expect(try await db.query("SELECT DATABASE()").rows == [[db.databaseName]])
    }
}

private actor EventLog {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

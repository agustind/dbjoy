import DBCore
import Foundation

public struct MySQLDriver: DatabaseDriver {
    public init() {}

    public var kind: DatabaseKind { .mysql }

    public func connect(_ config: ConnectionConfig, password: String?, database: String?) async throws -> any DatabaseConnection {
        let endpoint = MySQLEndpoint(
            host: config.host.isEmpty ? "localhost" : config.host, port: config.port, user: config.user,
            password: password.flatMap { $0.isEmpty ? nil : $0 }, database: database ?? config.database,
            sslMode: config.sslMode, readOnly: config.readOnly)
        return MySQLConnection(client: try await MySQLClient.open(endpoint))
    }
}

/// A MySQL session. MySQL's databases are what Postgres calls schemas, so DBJoy lists them as
/// databases and shows the connected one as the only schema; switching databases reconnects.
public final class MySQLConnection: DatabaseConnection {
    private let client: MySQLClient
    public let dialect: any SQLDialect = MySQLDialect()

    init(client: MySQLClient) {
        self.client = client
    }

    public var kind: DatabaseKind { .mysql }
    public var serverVersion: String { client.serverVersion }
    public var databaseName: String { client.database }

    // MARK: Execution

    public func execute(_ sql: String, maxRows: Int) async -> ExecutionResult {
        do {
            return try await client.perform { client, mysql in client.executeScript(mysql, sql: sql, maxRows: maxRows) }
        } catch {
            return ExecutionResult(error: error as? DatabaseError ?? DatabaseError(error.localizedDescription))
        }
    }

    /// Runs one statement. Parameters fill `?` placeholders.
    public func query(_ sql: String, parameters: [String?]) async throws -> QueryResult {
        try await client.perform { client, mysql in try client.exec(mysql, sql, parameters: parameters) }
    }

    @discardableResult
    public func executeInTransaction(_ statements: [TransactionStatement]) async throws -> [QueryResult] {
        try await client.perform { client, mysql in try client.runTransaction(mysql, statements) }
    }

    public func transactionStatus() async -> TransactionStatus {
        (try? await client.perform { client, mysql in client.transactionStatus(mysql) }) ?? .unknown
    }

    public func cancel() { client.cancel() }

    public func close() async { await client.close() }

    // MARK: Introspection

    public func listDatabases() async throws -> [String] {
        try await query("SHOW DATABASES").rows.compactMap { $0[0] }.sorted()
    }

    public func listSchemas() async throws -> [String] {
        databaseName.isEmpty ? [] : [databaseName]
    }

    public func defaultSchema() async throws -> String { databaseName }

    public func listObjects(schema: String) async throws -> [SchemaObject] {
        let tables = try await query("""
            SELECT TABLE_NAME, TABLE_TYPE, TABLE_COMMENT FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = ? ORDER BY TABLE_NAME
            """, parameters: [schema])
        let routines = try await query("""
            SELECT ROUTINE_NAME, ROUTINE_TYPE, DTD_IDENTIFIER, ROUTINE_COMMENT FROM information_schema.ROUTINES
            WHERE ROUTINE_SCHEMA = ? ORDER BY ROUTINE_NAME
            """, parameters: [schema])
        var objects = tables.rows.compactMap { row -> SchemaObject? in
            guard let name = row[0] else { return nil }
            let isTable = row[1] == "BASE TABLE"
            return SchemaObject(ref: ObjectRef(schema: schema, name: name, kind: isTable ? .table : .view),
                                comment: isTable ? Self.nonEmpty(row[2]) : nil)
        }
        objects += routines.rows.compactMap { row -> SchemaObject? in
            guard let name = row[0] else { return nil }
            return SchemaObject(ref: ObjectRef(schema: schema, name: name, kind: row[1] == "PROCEDURE" ? .procedure : .function),
                                comment: Self.nonEmpty(row[3]), returnType: row[2])
        }
        return objects
    }

    public func structure(of ref: ObjectRef) async throws -> TableStructure {
        let columns = try await query("""
            SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_COMMENT, ORDINAL_POSITION,
                   EXTRA, DATA_TYPE, GENERATION_EXPRESSION
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
            ORDER BY ORDINAL_POSITION
            """, parameters: [ref.schema, ref.name])
        let indexes = try await query("""
            SELECT INDEX_NAME, NON_UNIQUE, INDEX_TYPE, COLUMN_NAME, SUB_PART, EXPRESSION
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
            ORDER BY INDEX_NAME <> 'PRIMARY', INDEX_NAME, SEQ_IN_INDEX
            """, parameters: [ref.schema, ref.name])
        let checks = try await query("""
            SELECT c.CONSTRAINT_NAME, c.CHECK_CLAUSE
            FROM information_schema.TABLE_CONSTRAINTS t
            JOIN information_schema.CHECK_CONSTRAINTS c
              ON c.CONSTRAINT_SCHEMA = t.CONSTRAINT_SCHEMA AND c.CONSTRAINT_NAME = t.CONSTRAINT_NAME
            WHERE t.TABLE_SCHEMA = ? AND t.TABLE_NAME = ? AND t.CONSTRAINT_TYPE = 'CHECK'
            ORDER BY c.CONSTRAINT_NAME
            """, parameters: [ref.schema, ref.name])
        let comment = try await query("""
            SELECT TABLE_COMMENT, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
            """, parameters: [ref.schema, ref.name])

        // Indexes, in order, with their columns. Prefix lengths and functional parts are spelled out.
        var indexInfos: [IndexInfo] = []
        var parts: [[String]] = []
        for row in indexes.rows {
            guard let name = row[0] else { continue }
            let column = row[3] ?? row[5] ?? ""
            let part = row[3].map { quoteIdentifier($0) + (row[4].map { "(\($0))" } ?? "") } ?? "(\(row[5] ?? ""))"
            if indexInfos.last?.name == name {
                indexInfos[indexInfos.count - 1].columns.append(column)
                parts[parts.count - 1].append(part)
                continue
            }
            let isPrimary = name == "PRIMARY"
            let isUnique = row[1] == "0"
            indexInfos.append(IndexInfo(name: name, columns: [column], isUnique: isUnique, isPrimary: isPrimary,
                                        method: (row[2] ?? "").lowercased(), definition: "",
                                        constraintName: isPrimary || isUnique ? name : nil))
            parts.append([part])
        }
        let table = dialect.qualifiedName(ref)
        for (index, info) in indexInfos.enumerated() {
            let list = parts[index].joined(separator: ", ")
            indexInfos[index].definition = info.isPrimary
                ? "PRIMARY KEY (\(list))"
                : "CREATE \(info.isUnique ? "UNIQUE " : "")INDEX \(quoteIdentifier(info.name)) ON \(table) (\(list)) USING \(info.method.uppercased())"
        }
        let primaryKey = Set(indexInfos.first(where: \.isPrimary)?.columns ?? [])

        var constraints: [ConstraintInfo] = []
        for index in indexInfos where index.constraintName != nil {
            let cols = index.columns.map(quoteIdentifier).joined(separator: ", ")
            constraints.append(index.isPrimary
                ? ConstraintInfo(name: index.name, type: .primaryKey, definition: "PRIMARY KEY (\(cols))")
                : ConstraintInfo(name: index.name, type: .unique, definition: "UNIQUE (\(cols))"))
        }
        for fk in try await foreignKeys(where: "k.TABLE_SCHEMA = ? AND k.TABLE_NAME = ?", parameters: [ref.schema, ref.name]) {
            constraints.append(ConstraintInfo(name: fk.name, type: .foreignKey, definition: foreignKeyDefinition(fk)))
        }
        constraints += checks.rows.map { ConstraintInfo(name: $0[0] ?? "", type: .check, definition: "CHECK (\($0[1] ?? ""))") }

        return TableStructure(
            ref: ref,
            columns: columns.rows.map { row in
                let extra = row[6] ?? ""
                let generated = extra.contains("VIRTUAL GENERATED") || extra.contains("STORED GENERATED")
                return ColumnInfo(
                    name: row[0] ?? "", dataType: row[1] ?? "", isNullable: row[2] == "YES",
                    defaultValue: Self.columnDefault(row[3], dataType: row[7] ?? "", extra: extra, generation: row[8]),
                    comment: Self.nonEmpty(row[4]), ordinal: Int(row[5] ?? "") ?? 0,
                    isPrimaryKey: primaryKey.contains(row[0] ?? ""), isGenerated: generated,
                    isIdentity: extra.contains("auto_increment"), allowedValues: Self.enumValues(row[1] ?? ""))
            },
            indexes: indexInfos,
            constraints: constraints,
            comment: comment.rows.first.flatMap { $0[1] == "BASE TABLE" ? Self.nonEmpty($0[0]) : nil }
        )
    }

    private func quoteIdentifier(_ name: String) -> String { dialect.quoteIdentifier(name) }

    private static func nonEmpty(_ text: String?) -> String? {
        text.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A column's default as SQL. information_schema reports literals unquoted and expressions
    /// (flagged DEFAULT_GENERATED) as written; AUTO_INCREMENT and generated columns are reported the
    /// way Postgres reports identity columns, so editing the column keeps them.
    static func columnDefault(_ raw: String?, dataType: String, extra: String, generation: String?) -> String? {
        if extra.contains("GENERATED"), let generation, !generation.isEmpty, !extra.contains("DEFAULT_GENERATED") {
            return "GENERATED ALWAYS AS (\(generation)) \(extra.contains("STORED") ? "STORED" : "VIRTUAL")"
        }
        if extra.contains("auto_increment") { return "AUTO_INCREMENT" }
        guard let raw else { return nil }
        let numeric: Set<String> = ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "float", "double", "year", "bit"]
        var value: String
        if extra.contains("DEFAULT_GENERATED") {
            let bare = raw.wholeMatch(of: /(?i)(current_timestamp|now|localtime|localtimestamp)(\(\d*\))?/) != nil
            value = bare || raw.hasPrefix("(") ? raw : "(\(raw))"
        } else if numeric.contains(dataType.lowercased()) {
            value = raw
        } else {
            value = MySQLDialect().quoteLiteral(raw)
        }
        if let onUpdate = extra.range(of: "on update ", options: .caseInsensitive) {
            value += " ON UPDATE " + extra[onUpdate.upperBound...].trimmingCharacters(in: .whitespaces)
        }
        return value
    }

    /// The labels of an `enum('a','b')` column type.
    static func enumValues(_ columnType: String) -> [String]? {
        guard columnType.lowercased().hasPrefix("enum(") else { return nil }
        var values: [String] = []
        for token in SQLLexer.tokens(in: String(columnType.dropFirst(4))) where token.kind == .string {
            values.append(String(token.text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        return values
    }

    public func definition(of ref: ObjectRef) async throws -> String {
        let name = dialect.qualifiedName(ref)
        let (statement, column) = switch ref.kind {
        case .view, .materializedView: ("SHOW CREATE VIEW \(name)", 1)
        case .function: ("SHOW CREATE FUNCTION \(name)", 2)
        case .procedure: ("SHOW CREATE PROCEDURE \(name)", 2)
        case .table, .foreignTable: ("SHOW CREATE TABLE \(name)", 1)
        }
        guard let row = try await query(statement).rows.first, column < row.count, let ddl = row[column] else {
            throw DatabaseError("MySQL didn't return the definition of \(ref). You may lack the privileges to see it.")
        }
        return ddl + ";"
    }

    public func parameters(of routine: ObjectRef) async throws -> [RoutineParameter] {
        let exists = try await query("""
            SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ? AND ROUTINE_NAME = ? AND ROUTINE_TYPE = ?
            """, parameters: [routine.schema, routine.name, routine.kind == .procedure ? "PROCEDURE" : "FUNCTION"])
        guard exists.rows.first?.first == "1" else {
            throw DatabaseError("\(routine) no longer exists. Refresh the sidebar and try again.")
        }
        // Position 0 is a function's return value.
        let result = try await query("""
            SELECT PARAMETER_NAME, DTD_IDENTIFIER, PARAMETER_MODE FROM information_schema.PARAMETERS
            WHERE SPECIFIC_SCHEMA = ? AND SPECIFIC_NAME = ? AND ROUTINE_TYPE = ? AND ORDINAL_POSITION > 0
            ORDER BY ORDINAL_POSITION
            """, parameters: [routine.schema, routine.name, routine.kind == .procedure ? "PROCEDURE" : "FUNCTION"])
        return result.rows.map { row in
            let mode: RoutineParameter.Mode = switch row[2] {
            case "OUT": .out
            case "INOUT": .inOut
            default: .in
            }
            return RoutineParameter(name: row[0] ?? "", type: row[1] ?? "", mode: mode)
        }
    }

    // MARK: Relationships

    private func foreignKeys(where condition: String, parameters: [String?]) async throws -> [ForeignKeyInfo] {
        let result = try await query("""
            SELECT k.CONSTRAINT_NAME, k.TABLE_SCHEMA, k.TABLE_NAME, k.REFERENCED_TABLE_SCHEMA, k.REFERENCED_TABLE_NAME,
                   k.COLUMN_NAME, k.REFERENCED_COLUMN_NAME, r.UPDATE_RULE, r.DELETE_RULE
            FROM information_schema.KEY_COLUMN_USAGE k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS r
              ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
                 AND r.TABLE_NAME = k.TABLE_NAME
            WHERE k.REFERENCED_TABLE_NAME IS NOT NULL AND \(condition)
            ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """, parameters: parameters)
        var keys: [ForeignKeyInfo] = []
        for row in result.rows {
            let table = ObjectRef(schema: row[1] ?? "", name: row[2] ?? "", kind: .table)
            if let last = keys.last, last.name == row[0], last.table == table {
                keys[keys.count - 1].columns.append(row[5] ?? "")
                keys[keys.count - 1].referencedColumns.append(row[6] ?? "")
                continue
            }
            keys.append(ForeignKeyInfo(
                name: row[0] ?? "", table: table, columns: [row[5] ?? ""],
                referencedTable: ObjectRef(schema: row[3] ?? "", name: row[4] ?? "", kind: .table),
                referencedColumns: [row[6] ?? ""], onUpdate: row[7] ?? "NO ACTION", onDelete: row[8] ?? "NO ACTION"))
        }
        return keys
    }

    private func foreignKeyDefinition(_ fk: ForeignKeyInfo) -> String {
        "FOREIGN KEY (\(fk.columns.map(quoteIdentifier).joined(separator: ", "))) "
            + "REFERENCES \(dialect.qualifiedName(fk.referencedTable)) (\(fk.referencedColumns.map(quoteIdentifier).joined(separator: ", "))) "
            + "ON UPDATE \(fk.onUpdate) ON DELETE \(fk.onDelete)"
    }

    public func foreignKeys(schema: String) async throws -> [ForeignKeyInfo] {
        try await foreignKeys(where: "k.TABLE_SCHEMA = ?", parameters: [schema])
    }

    public func relations(of ref: ObjectRef) async throws -> TableRelations {
        guard !ref.kind.isRoutine else { return TableRelations() }
        let outgoing = try await foreignKeys(where: "k.TABLE_SCHEMA = ? AND k.TABLE_NAME = ?", parameters: [ref.schema, ref.name])
        let incoming = try await foreignKeys(where: "k.REFERENCED_TABLE_SCHEMA = ? AND k.REFERENCED_TABLE_NAME = ?",
                                             parameters: [ref.schema, ref.name])
        // VIEW_TABLE_USAGE needs MySQL 8.0.13 or later; older servers just show no view dependencies.
        let usage = """
            SELECT u.%1$@_SCHEMA, u.%1$@_NAME, t.TABLE_TYPE
            FROM information_schema.VIEW_TABLE_USAGE u
            JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = u.%1$@_SCHEMA AND t.TABLE_NAME = u.%1$@_NAME
            WHERE u.%2$@_SCHEMA = ? AND u.%2$@_NAME = ? ORDER BY 1, 2
            """
        func deps(_ sql: String, _ type: String) async -> [DependencyInfo] {
            let rows = (try? await query(sql, parameters: [ref.schema, ref.name]).rows) ?? []
            return rows.compactMap { row in
                guard let schema = row[0], let name = row[1] else { return nil }
                let kind: ObjectKind = row[2] == "BASE TABLE" ? .table : .view
                return DependencyInfo(object: ObjectRef(schema: schema, name: name, kind: kind), dependencyType: type)
            }
        }
        return TableRelations(outgoing: outgoing, incoming: incoming,
                              dependents: await deps(String(format: usage, "VIEW", "TABLE"), "uses this"),
                              dependencies: await deps(String(format: usage, "TABLE", "VIEW"), "used by this"))
    }

    public func columnsByTable(schema: String) async throws -> [String: [ColumnInfo]] {
        let result = try await query("""
            SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, ORDINAL_POSITION, COLUMN_KEY
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = ?
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """, parameters: [schema])
        var map: [String: [ColumnInfo]] = [:]
        for row in result.rows {
            guard let table = row[0], let name = row[1] else { continue }
            map[table, default: []].append(ColumnInfo(name: name, dataType: row[2] ?? "", isNullable: row[3] == "YES",
                                                      ordinal: Int(row[4] ?? "") ?? 0, isPrimaryKey: row[5] == "PRI"))
        }
        return map
    }

    public func schemaSnapshot(schema: String) async throws -> SchemaSnapshot {
        throw DatabaseError("Schema compare works with PostgreSQL databases only.")
    }

    // MARK: Data

    public func fetchRows(of ref: ObjectRef, request: RowRequest) async throws -> QueryResult {
        try await query(dialect.selectStatement(for: ref, request: request))
    }

    public func rowCount(of ref: ObjectRef, request: RowRequest) async throws -> RowCount? {
        let hasFilters = request.filters.contains { $0.isEnabled }
        if !hasFilters, ref.kind == .table {
            let estimate = try await query("""
                SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
                """, parameters: [ref.schema, ref.name]).rows.first?.first.flatMap { $0 }.flatMap { Int($0) }
            if let estimate, estimate > 1_000_000 {
                return RowCount(value: estimate, isEstimate: true)
            }
        }
        // Give up after 5 seconds rather than hold the connection.
        let sql = dialect.countStatement(for: ref, request: request)
            .replacingOccurrences(of: "SELECT COUNT(*)", with: "SELECT /*+ MAX_EXECUTION_TIME(5000) */ COUNT(*)")
        guard let value = try? await query(sql).rows.first?.first.flatMap({ $0 }).flatMap({ Int($0) }) else { return nil }
        return RowCount(value: value, isEstimate: false)
    }

    public func streamRows(of refs: [ObjectRef], batchSize: Int,
                           handler: @Sendable (RowStreamEvent) async throws -> Void) async throws {
        // Reuse the caller's transaction if one is open; otherwise take a consistent snapshot.
        let ownsTransaction = await transactionStatus() == .idle
        if ownsTransaction {
            _ = try await query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            _ = try await query("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")
        }
        do {
            for ref in refs {
                try Task.checkCancellation()
                let sql = "SELECT * FROM \(dialect.qualifiedName(ref))"
                let columns = try await client.perform { client, mysql in try client.beginStream(mysql, sql: sql) }
                try await handler(.begin(ref, columns))
                var total = 0
                while true {
                    try Task.checkCancellation()
                    let rows = try await client.perform { client, mysql in try client.fetchStream(mysql, limit: batchSize) }
                    if rows.isEmpty { break }
                    total += rows.count
                    try await handler(.rows(ref, rows))
                    if rows.count < batchSize { break }
                }
                try await client.perform { client, _ in client.endStream() }
                try await handler(.end(ref, rowCount: total))
            }
            if ownsTransaction { _ = try await query("COMMIT") }
        } catch {
            _ = try? await client.perform { client, _ in client.endStream() }
            if ownsTransaction { _ = try? await query("ROLLBACK") }
            throw error
        }
    }
}

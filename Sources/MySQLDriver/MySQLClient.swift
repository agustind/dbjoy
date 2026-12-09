import CMySQL
import DBCore
import Foundation

/// Where to connect. Kept to reconnect after the server drops the link, and to open the side
/// connection that cancels a running query.
struct MySQLEndpoint: Sendable {
    var host: String
    var port: Int
    var user: String
    var password: String?
    /// Empty picks the first database the user can see.
    var database: String
    var sslMode: SSLMode
    var readOnly: Bool
}

/// How a column's bytes become the text DBJoy shows.
enum MySQLRendering: Sendable {
    case text
    /// Binary strings and geometry as `0x…` hex, since their bytes are rarely valid UTF-8.
    case hex
    /// BIT(n) as its integer value.
    case bit
}

struct MySQLField: Sendable {
    var column: ResultColumn
    var rendering: MySQLRendering
}

typealias MySQLHandle = UnsafeMutablePointer<MYSQL>

/// Thin wrapper around a libmysqlclient connection. All calls for a connection happen on its
/// serial queue; `cancel()`, which kills the running query from a second connection, is the only
/// call made from other threads.
final class MySQLClient: @unchecked Sendable {
    private let queue: DispatchQueue
    private var mysql: MySQLHandle?
    private var endpoint: MySQLEndpoint
    private let threadLock = NSLock()
    /// The server's ID for this session, for `KILL QUERY`.
    private var threadID: UInt = 0
    /// Set when the server dropped the link; the next call reconnects.
    private var isBroken = false
    /// The result being read by `fetchStream`.
    private var stream: (result: UnsafeMutablePointer<MYSQL_RES>, fields: [MySQLField])?

    private(set) var serverVersion = ""
    /// The database this session uses.
    private(set) var database = ""

    private init(mysql: MySQLHandle, endpoint: MySQLEndpoint, queue: DispatchQueue) {
        self.mysql = mysql
        self.endpoint = endpoint
        self.queue = queue
    }

    deinit {
        if let mysql { mysql_close(mysql) }
    }

    static func open(_ endpoint: MySQLEndpoint) async throws -> MySQLClient {
        let queue = DispatchQueue(label: "dbjoy.mysql.connection", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let client = MySQLClient(mysql: try Self.connect(endpoint), endpoint: endpoint, queue: queue)
                    try client.didConnect()
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Opens a session. A host starting with "/" is a Unix socket; any other host, including
    /// localhost, is reached over TCP so the port always applies.
    private static func connect(_ endpoint: MySQLEndpoint, database: String? = nil) throws -> MySQLHandle {
        guard let mysql = mysql_init(nil) else { throw DatabaseError("Out of memory while connecting") }
        var timeout: UInt32 = 10
        mysql_options(mysql, MYSQL_OPT_CONNECT_TIMEOUT, &timeout)
        var sslMode = sslModeValue(endpoint.sslMode)
        mysql_options(mysql, MYSQL_OPT_SSL_MODE, &sslMode)
        mysql_options(mysql, MYSQL_SET_CHARSET_NAME, "utf8mb4")
        let isSocket = endpoint.host.hasPrefix("/")
        var protocolType = UInt32(isSocket ? MYSQL_PROTOCOL_SOCKET.rawValue : MYSQL_PROTOCOL_TCP.rawValue)
        mysql_options(mysql, MYSQL_OPT_PROTOCOL, &protocolType)
        mysql_options4(mysql, MYSQL_OPT_CONNECT_ATTR_ADD, "program_name", "DBJoy")

        // Scripts run as one request, and UPDATE counts the rows it matched (as Postgres does) rather
        // than the rows whose values changed, so row-count guards hold when a value stays the same.
        let flags = UInt(CLIENT_MULTI_STATEMENTS) | UInt(CLIENT_FOUND_ROWS)
        let connected = mysql_real_connect(
            mysql, isSocket ? nil : endpoint.host, endpoint.user, endpoint.password,
            (database ?? endpoint.database).isEmpty ? nil : database ?? endpoint.database,
            UInt32(endpoint.port), isSocket ? endpoint.host : nil, flags)
        guard connected != nil else {
            let error = Self.error(mysql)
            mysql_close(mysql)
            throw error
        }
        return mysql
    }

    private static func sslModeValue(_ mode: SSLMode) -> UInt32 {
        switch mode {
        case .disable: SSL_MODE_DISABLED.rawValue
        case .allow, .prefer: SSL_MODE_PREFERRED.rawValue
        case .require: SSL_MODE_REQUIRED.rawValue
        case .verifyCA: SSL_MODE_VERIFY_CA.rawValue
        case .verifyFull: SSL_MODE_VERIFY_IDENTITY.rawValue
        }
    }

    /// Runs on the connection queue right after (re)connecting.
    private func didConnect() throws {
        guard let mysql else { return }
        threadLock.withLock { threadID = UInt(mysql_thread_id(mysql)) }
        serverVersion = String(cString: mysql_get_server_info(mysql))
        if endpoint.readOnly {
            // Unlike START TRANSACTION READ ONLY, this also stops DDL, which commits implicitly.
            _ = try exec(mysql, "SET SESSION TRANSACTION READ ONLY")
        }
        if endpoint.database.isEmpty {
            // Like Postgres, a session always has a database: the first one that isn't MySQL's own.
            let system: Set<String> = ["information_schema", "mysql", "performance_schema", "sys"]
            let names = try exec(mysql, "SHOW DATABASES").rows.compactMap { $0.first ?? nil }
            if let first = names.first(where: { !system.contains($0) }) {
                guard mysql_select_db(mysql, first) == 0 else { throw Self.error(mysql) }
                threadLock.withLock { endpoint.database = first }
            }
        }
        database = endpoint.database
    }

    // MARK: Execution plumbing

    /// Runs `body` on the connection queue with a live connection, reconnecting if the link dropped.
    func perform<T: Sendable>(_ body: @escaping @Sendable (MySQLClient, MySQLHandle) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let mysql = try self.liveConnection()
                    continuation.resume(returning: try body(self, mysql))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func liveConnection() throws -> MySQLHandle {
        guard let current = mysql else { throw DatabaseError("Connection is closed") }
        guard isBroken else { return current }
        let fresh: MySQLHandle
        do {
            fresh = try Self.connect(endpoint)
        } catch {
            throw DatabaseError("Lost connection to server: " + error.localizedDescription)
        }
        mysql_close(current)
        mysql = fresh
        isBroken = false
        try didConnect()
        return fresh
    }

    /// Stops the running statement by killing it from a second connection, the only way MySQL offers.
    func cancel() {
        let (id, endpoint) = threadLock.withLock { (threadID, endpoint) }
        guard id != 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let killer = try? Self.connect(endpoint, database: "") else { return }
            _ = mysql_query(killer, "KILL QUERY \(id)")
            mysql_close(killer)
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.endStream()
                if let mysql = self.mysql { mysql_close(mysql) }
                self.mysql = nil
                self.threadLock.withLock { self.threadID = 0 }
                continuation.resume()
            }
        }
    }

    // MARK: Queue-confined operations (call only inside `perform`)

    func transactionStatus(_ mysql: MySQLHandle) -> TransactionStatus {
        mysql.pointee.server_status & UInt32(SERVER_STATUS_IN_TRANS.rawValue) != 0 ? .inTransaction : .idle
    }

    /// Executes a script as one multi-statement request, streaming each result so at most
    /// `maxRows` rows per result are kept in memory.
    func executeScript(_ mysql: MySQLHandle, sql: String, maxRows: Int) -> ExecutionResult {
        let start = Date()
        let statements = SQLSplitter.split(sql)
        var results: [QueryResult] = []
        var error: DatabaseError?

        func statementText() -> String? {
            results.count < statements.count ? statements[results.count].text : nil
        }

        if mysql_real_query(mysql, sql, UInt(sql.utf8.count)) != 0 {
            error = failure(mysql)
        } else {
            while true {
                if let result = mysql_use_result(mysql) {
                    let fields = describe(result)
                    var rows: [[String?]] = []
                    var count = 0
                    while let row = mysql_fetch_row(result) {
                        count += 1
                        if rows.count < maxRows { rows.append(read(row, result, fields)) }
                    }
                    mysql_free_result(result)
                    if mysql_errno(mysql) != 0 {
                        error = failure(mysql)
                        break
                    }
                    let text = statementText()
                    results.append(QueryResult(columns: fields.map(\.column), rows: rows, commandTag: "SELECT \(count)",
                                               rowsAffected: count, truncated: count > rows.count, statement: text))
                } else if mysql_field_count(mysql) == 0 {
                    let text = statementText()
                    let affected = Int(truncatingIfNeeded: mysql_affected_rows(mysql))
                    let verb = text.flatMap { SQLLexer.firstKeyword(in: $0) } ?? "OK"
                    results.append(QueryResult(commandTag: affected > 0 ? "\(verb) \(affected)" : verb,
                                               rowsAffected: max(affected, 0), statement: text))
                } else {
                    error = failure(mysql)
                    break
                }
                let next = mysql_next_result(mysql)
                if next > 0 { error = failure(mysql) }
                if next != 0 { break }
            }
        }
        var notices: [String] = []
        if error == nil, mysql_warning_count(mysql) > 0, let warnings = try? exec(mysql, "SHOW WARNINGS") {
            notices = warnings.rows.map { "\($0[0] ?? "Note") \($0[1] ?? ""): \($0[2] ?? "")" }
        }
        return ExecutionResult(results: results, error: error, notices: notices,
                               duration: Date().timeIntervalSince(start), transactionStatus: transactionStatus(mysql))
    }

    /// Runs SQL and returns its last result. `?` placeholders take `parameters`, quoted on the client.
    func exec(_ mysql: MySQLHandle, _ sql: String, parameters: [String?] = []) throws -> QueryResult {
        let text = parameters.isEmpty ? sql : Self.bind(sql, parameters)
        guard mysql_real_query(mysql, text, UInt(text.utf8.count)) == 0 else { throw failure(mysql) }
        var last = QueryResult(statement: sql)
        while true {
            if let result = mysql_store_result(mysql) {
                let fields = describe(result)
                var rows: [[String?]] = []
                while let row = mysql_fetch_row(result) { rows.append(read(row, result, fields)) }
                mysql_free_result(result)
                last = QueryResult(columns: fields.map(\.column), rows: rows, commandTag: "SELECT \(rows.count)",
                                   rowsAffected: rows.count, statement: sql)
            } else if mysql_field_count(mysql) == 0 {
                let affected = Int(truncatingIfNeeded: mysql_affected_rows(mysql))
                last = QueryResult(commandTag: "OK", rowsAffected: max(affected, 0), statement: sql)
            } else {
                throw failure(mysql)
            }
            let next = mysql_next_result(mysql)
            if next > 0 { throw failure(mysql) }
            if next < 0 { return last }
        }
    }

    func runTransaction(_ mysql: MySQLHandle, _ statements: [TransactionStatement]) throws -> [QueryResult] {
        let wasInTransaction = transactionStatus(mysql).isInTransaction
        // Inside an open transaction, use a savepoint so we only roll back our own work.
        _ = try exec(mysql, wasInTransaction ? "SAVEPOINT dbjoy_apply" : "START TRANSACTION")
        do {
            var results: [QueryResult] = []
            for statement in statements {
                let result = try exec(mysql, statement.sql)
                results.append(result)
                if let expected = statement.expectedRows, let affected = result.rowsAffected, affected != expected {
                    throw DatabaseError(
                        "Expected \(expected) row(s) to be affected but \(affected) were. All changes were rolled back.",
                        detail: statement.sql)
                }
            }
            _ = try exec(mysql, wasInTransaction ? "RELEASE SAVEPOINT dbjoy_apply" : "COMMIT")
            return results
        } catch {
            _ = try? exec(mysql, wasInTransaction ? "ROLLBACK TO SAVEPOINT dbjoy_apply" : "ROLLBACK")
            throw error
        }
    }

    // MARK: Streaming

    /// Starts reading a query's rows without buffering them; read them with `fetchStream`.
    func beginStream(_ mysql: MySQLHandle, sql: String) throws -> [ResultColumn] {
        endStream()
        guard mysql_real_query(mysql, sql, UInt(sql.utf8.count)) == 0 else { throw failure(mysql) }
        guard let result = mysql_use_result(mysql) else { throw failure(mysql) }
        let fields = describe(result)
        stream = (result, fields)
        return fields.map(\.column)
    }

    /// Up to `limit` more rows of the stream; fewer means it's done.
    func fetchStream(_ mysql: MySQLHandle, limit: Int) throws -> [[String?]] {
        guard let (result, fields) = stream else { return [] }
        var rows: [[String?]] = []
        while rows.count < limit, let row = mysql_fetch_row(result) { rows.append(read(row, result, fields)) }
        if rows.count < limit, mysql_errno(mysql) != 0 {
            let error = failure(mysql)
            endStream()
            throw error
        }
        return rows
    }

    /// Frees the stream's result, reading past any rows left.
    func endStream() {
        guard let (result, _) = stream else { return }
        mysql_free_result(result)
        stream = nil
    }

    // MARK: Result helpers

    private func describe(_ result: UnsafeMutablePointer<MYSQL_RES>) -> [MySQLField] {
        let count = Int(mysql_num_fields(result))
        guard count > 0, let fields = mysql_fetch_fields(result) else { return [] }
        return (0..<count).map { Self.field(fields[$0]) }
    }

    static func field(_ field: MYSQL_FIELD) -> MySQLField {
        let isBinary = field.charsetnr == 63
        let unsigned = field.flags & UInt32(UNSIGNED_FLAG) != 0 ? " unsigned" : ""
        let name = String(cString: field.name)
        func make(_ type: String, _ category: ValueCategory, _ rendering: MySQLRendering = .text) -> MySQLField {
            MySQLField(column: ResultColumn(name: name, typeName: type, category: category), rendering: rendering)
        }
        switch field.type {
        case MYSQL_TYPE_TINY: return make("tinyint" + unsigned, .number)
        case MYSQL_TYPE_SHORT: return make("smallint" + unsigned, .number)
        case MYSQL_TYPE_INT24: return make("mediumint" + unsigned, .number)
        case MYSQL_TYPE_LONG: return make("int" + unsigned, .number)
        case MYSQL_TYPE_LONGLONG: return make("bigint" + unsigned, .number)
        case MYSQL_TYPE_DECIMAL, MYSQL_TYPE_NEWDECIMAL: return make("decimal" + unsigned, .number)
        case MYSQL_TYPE_FLOAT: return make("float", .number)
        case MYSQL_TYPE_DOUBLE: return make("double", .number)
        case MYSQL_TYPE_YEAR: return make("year", .number)
        case MYSQL_TYPE_BIT: return make("bit", .number, .bit)
        case MYSQL_TYPE_DATE, MYSQL_TYPE_NEWDATE: return make("date", .temporal)
        case MYSQL_TYPE_TIME, MYSQL_TYPE_TIME2: return make("time", .temporal)
        case MYSQL_TYPE_DATETIME, MYSQL_TYPE_DATETIME2: return make("datetime", .temporal)
        case MYSQL_TYPE_TIMESTAMP, MYSQL_TYPE_TIMESTAMP2: return make("timestamp", .temporal)
        case MYSQL_TYPE_JSON: return make("json", .json)
        case MYSQL_TYPE_NULL: return make("null", .other)
        case MYSQL_TYPE_GEOMETRY: return make("geometry", .binary, .hex)
        case MYSQL_TYPE_TINY_BLOB, MYSQL_TYPE_MEDIUM_BLOB, MYSQL_TYPE_LONG_BLOB, MYSQL_TYPE_BLOB:
            return isBinary ? make("blob", .binary, .hex) : make("text", .text)
        case MYSQL_TYPE_VARCHAR, MYSQL_TYPE_VAR_STRING, MYSQL_TYPE_STRING, MYSQL_TYPE_ENUM, MYSQL_TYPE_SET:
            if field.flags & UInt32(ENUM_FLAG) != 0 { return make("enum", .text) }
            if field.flags & UInt32(SET_FLAG) != 0 { return make("set", .text) }
            let fixed = field.type == MYSQL_TYPE_STRING
            if isBinary { return make(fixed ? "binary" : "varbinary", .binary, .hex) }
            return make(fixed ? "char" : "varchar", .text)
        default:
            return isBinary ? make("binary", .binary, .hex) : make("text", .other)
        }
    }

    private func read(_ row: MYSQL_ROW, _ result: UnsafeMutablePointer<MYSQL_RES>, _ fields: [MySQLField]) -> [String?] {
        guard let lengths = mysql_fetch_lengths(result) else { return fields.map { _ in nil } }
        return fields.indices.map { i in
            guard let pointer = row[i] else { return nil }
            let bytes = UnsafeRawBufferPointer(start: pointer, count: Int(lengths[i]))
            return Self.render(bytes, fields[i].rendering)
        }
    }

    static func render(_ bytes: UnsafeRawBufferPointer, _ rendering: MySQLRendering) -> String {
        switch rendering {
        case .text:
            return String(decoding: bytes, as: UTF8.self)
        case .hex:
            return "0x" + bytes.map { String(format: "%02X", $0) }.joined()
        case .bit:
            return String(bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        }
    }

    /// The last error, marking the connection for a reconnect when the server dropped it.
    private func failure(_ mysql: MySQLHandle) -> DatabaseError {
        let code = mysql_errno(mysql)
        if code == CR_SERVER_GONE_ERROR || code == CR_SERVER_LOST { isBroken = true }
        return Self.error(mysql)
    }

    private static func error(_ mysql: MySQLHandle) -> DatabaseError {
        let message = String(cString: mysql_error(mysql))
        let state = String(cString: mysql_sqlstate(mysql))
        return DatabaseError(message.isEmpty ? "Unknown error" : message, detail: nil, hint: nil,
                             sqlState: state == "00000" || state == "HY000" ? nil : state)
    }

    /// Replaces each `?` outside quotes with the matching parameter as a literal.
    static func bind(_ sql: String, _ parameters: [String?]) -> String {
        let dialect = MySQLDialect()
        var output = ""
        var values = parameters.makeIterator()
        var quote: Character?
        var escaped = false
        for character in sql {
            if let open = quote {
                output.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\", open != "`" {
                    escaped = true
                } else if character == open {
                    quote = nil
                }
            } else if character == "?" {
                output += values.next().flatMap { $0.map(dialect.quoteLiteral) } ?? "NULL"
            } else {
                if character == "'" || character == "\"" || character == "`" { quote = character }
                output.append(character)
            }
        }
        return output
    }
}

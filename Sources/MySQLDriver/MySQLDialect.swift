import DBCore
import Foundation

public struct MySQLDialect: SQLDialect {
    public init() {}

    // MARK: Quoting

    public func quoteIdentifier(_ identifier: String) -> String {
        "`" + identifier.replacingOccurrences(of: "`", with: "``") + "`"
    }

    /// A string literal. Text with backslashes (or NUL) becomes a hex literal, which reads the same
    /// whether or not the server treats backslashes as escapes (`NO_BACKSLASH_ESCAPES`).
    public func quoteLiteral(_ value: String) -> String {
        if value.contains("\\") || value.contains("\0") {
            return "_utf8mb4 X'" + value.utf8.map { String(format: "%02X", $0) }.joined() + "'"
        }
        return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    // MARK: Browsing

    public func selectStatement(for ref: ObjectRef, request: RowRequest) -> String {
        var sql = "SELECT * FROM \(qualifiedName(ref))" + whereClause(for: request)
        if !request.sort.isEmpty {
            sql += " ORDER BY " + request.sort.map { "\(quoteIdentifier($0.column)) \($0.ascending ? "ASC" : "DESC")" }
                .joined(separator: ", ")
        }
        sql += " LIMIT \(request.limit)"
        if request.offset > 0 { sql += " OFFSET \(request.offset)" }
        return sql
    }

    public func countStatement(for ref: ObjectRef, request: RowRequest) -> String {
        "SELECT COUNT(*) FROM \(qualifiedName(ref))" + whereClause(for: request)
    }

    private func whereClause(for request: RowRequest) -> String {
        let conditions = request.filters.filter(\.isEnabled).compactMap { filterExpression($0, columns: request.columns) }
        return conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
    }

    public func filterExpression(_ filter: RowFilter, columns: [String]) -> String? {
        if filter.op == .rawSQL {
            let raw = filter.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : "(\(raw))"
        }
        if let column = filter.column {
            return condition(column: column, op: filter.op, value: filter.value, compareAsText: false)
        }
        // Any column: match the text representation of every column.
        guard filter.op.takesValue, !filter.value.isEmpty, !columns.isEmpty else { return nil }
        let parts = columns.compactMap { condition(column: $0, op: filter.op, value: filter.value, compareAsText: true) }
        let negated: Set<FilterOperator> = [.notContains, .notEquals, .notLike, .notInList]
        return "(" + parts.joined(separator: negated.contains(filter.op) ? " AND " : " OR ") + ")"
    }

    /// Contains / starts with / ends with use `!` as the LIKE escape, since backslashes mean different
    /// things depending on the server's SQL mode. With the default collations LIKE ignores case.
    private func condition(column: String, op: FilterOperator, value: String, compareAsText: Bool) -> String? {
        let col = quoteIdentifier(column)
        let text = "CAST(\(col) AS CHAR)"
        func like(_ pattern: String, negated: Bool = false) -> String {
            "\(text) \(negated ? "NOT LIKE" : "LIKE") \(quoteLiteral(pattern)) ESCAPE '!'"
        }
        switch op {
        case .equals, .notEquals, .less, .greater, .lessOrEqual, .greaterOrEqual:
            return "\(compareAsText ? text : col) \(op.rawValue) \(quoteLiteral(value))"
        case .contains: return like("%" + escapeLike(value) + "%")
        case .notContains: return like("%" + escapeLike(value) + "%", negated: true)
        case .startsWith: return like(escapeLike(value) + "%")
        case .endsWith: return like("%" + escapeLike(value))
        case .like: return "\(text) LIKE \(quoteLiteral(value))"
        case .notLike: return "\(text) NOT LIKE \(quoteLiteral(value))"
        case .inList, .notInList:
            let items = value.split(separator: ",").map { quoteLiteral($0.trimmingCharacters(in: .whitespaces)) }
            guard !items.isEmpty else { return nil }
            return "\(compareAsText ? text : col) \(op == .inList ? "IN" : "NOT IN") (\(items.joined(separator: ", ")))"
        case .isNull: return "\(col) IS NULL"
        case .isNotNull: return "\(col) IS NOT NULL"
        case .rawSQL: return nil
        }
    }

    private func escapeLike(_ value: String) -> String {
        value.replacingOccurrences(of: "!", with: "!!")
            .replacingOccurrences(of: "%", with: "!%")
            .replacingOccurrences(of: "_", with: "!_")
    }

    // MARK: Row edits

    public func statement(for change: RowChange, in table: ObjectRef) -> String {
        let name = qualifiedName(table)
        switch change {
        case let .update(key, values):
            let assignments = values.map { "\(quoteIdentifier($0.column)) = \(sqlValue($0.value))" }
            return "UPDATE \(name) SET \(assignments.joined(separator: ", ")) WHERE \(whereClause(key));"
        case let .insert(values):
            let explicit = values.filter { $0.value != .defaultValue }
            let cols = explicit.map { quoteIdentifier($0.column) }.joined(separator: ", ")
            let vals = explicit.map { sqlValue($0.value) }.joined(separator: ", ")
            // MySQL has no DEFAULT VALUES; empty lists mean the same.
            return "INSERT INTO \(name) (\(cols)) VALUES (\(vals));"
        case let .delete(key):
            return "DELETE FROM \(name) WHERE \(whereClause(key));"
        }
    }

    // MARK: Schema changes

    /// A column as MySQL spells it in ADD COLUMN, MODIFY COLUMN and CREATE TABLE. MODIFY replaces the
    /// whole definition, so AUTO_INCREMENT and generation expressions, which the structure reports
    /// as the column's default, are written back too.
    func columnDefinition(_ column: ColumnDefinition) -> String {
        var def = "\(quoteIdentifier(column.name.trimmingCharacters(in: .whitespaces))) \(column.dataType)"
        let defaultValue = column.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAutoIncrement = defaultValue.uppercased() == "AUTO_INCREMENT"
        if defaultValue.uppercased().hasPrefix("GENERATED") { def += " \(defaultValue)" }
        def += column.isNullable ? " NULL" : " NOT NULL"
        if isAutoIncrement {
            def += " AUTO_INCREMENT"
        } else if !defaultValue.isEmpty, !defaultValue.uppercased().hasPrefix("GENERATED") {
            def += " DEFAULT \(columnDefault(defaultValue))"
        }
        if !column.comment.isEmpty { def += " COMMENT \(quoteLiteral(column.comment))" }
        return def
    }

    /// A column default. MySQL takes literals and CURRENT_TIMESTAMP as they are, but any other
    /// expression only in parentheses.
    func columnDefault(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // As the structure reports it: CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP.
        if text.range(of: " ON UPDATE ", options: .caseInsensitive) != nil { return text }
        let expression = defaultExpression(text)
        let bare: Set<String> = ["TRUE", "FALSE", "NULL", "CURRENT_TIMESTAMP", "LOCALTIME", "LOCALTIMESTAMP"]
        if bare.contains(expression.uppercased())
            || expression.wholeMatch(of: /(_utf8mb4 )?[bBxX]?'([^']|'')*'/) != nil
            || isParenthesized(expression)
            || expression.wholeMatch(of: /[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?/) != nil
            || expression.wholeMatch(of: /(?i)(current_timestamp|now|localtime|localtimestamp)\s*\(\s*\d*\s*\)/) != nil {
            return expression
        }
        return "(\(expression))"
    }

    /// Whether the whole expression sits in one pair of parentheses: `(a + b)`, but not `(a) + (b)`.
    private func isParenthesized(_ expression: String) -> Bool {
        guard expression.hasPrefix("("), expression.hasSuffix(")") else { return false }
        var depth = 0
        for token in SQLLexer.tokens(in: expression) where token.kind == .punctuation {
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth == 0 { return token.range.upperBound == expression.utf16.count }
        }
        return false
    }

    public func statements(for change: TableSchemaChange) -> [String] {
        let table = qualifiedName(change.table)
        var statements: [String] = []
        let originals = Dictionary(change.original.compactMap { c in c.originalName.map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        let keptNames = Set(change.columns.compactMap(\.originalName))

        for constraint in change.droppedConstraints {
            statements.append(constraint == "PRIMARY"
                ? "ALTER TABLE \(table) DROP PRIMARY KEY;"
                : "ALTER TABLE \(table) DROP CONSTRAINT \(quoteIdentifier(constraint));")
        }
        for index in change.droppedIndexes {
            statements.append(index == "PRIMARY"
                ? "ALTER TABLE \(table) DROP PRIMARY KEY;"
                : "DROP INDEX \(quoteIdentifier(index)) ON \(table);")
        }
        for original in change.original where !keptNames.contains(original.originalName ?? "") {
            statements.append("ALTER TABLE \(table) DROP COLUMN \(quoteIdentifier(original.originalName ?? original.name));")
        }

        for column in change.columns {
            let name = column.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let col = quoteIdentifier(name)
            guard let originalName = column.originalName, let original = originals[originalName] else {
                statements.append("ALTER TABLE \(table) ADD COLUMN \(columnDefinition(column));")
                continue
            }
            if name != originalName {
                statements.append("ALTER TABLE \(table) RENAME COLUMN \(quoteIdentifier(originalName)) TO \(col);")
            }
            let isSpecial = { (value: String) in
                let upper = value.uppercased()
                return upper == "AUTO_INCREMENT" || upper.hasPrefix("GENERATED")
            }
            let typeChanged = column.dataType.trimmingCharacters(in: .whitespaces) != original.dataType
            let defaultChanged = column.defaultValue != original.defaultValue
            if typeChanged || column.isNullable != original.isNullable || column.comment != original.comment
                || (defaultChanged && (isSpecial(column.defaultValue) || isSpecial(original.defaultValue))) {
                statements.append("ALTER TABLE \(table) MODIFY COLUMN \(columnDefinition(column));")
            } else if defaultChanged {
                statements.append(column.defaultValue.isEmpty
                    ? "ALTER TABLE \(table) ALTER COLUMN \(col) DROP DEFAULT;"
                    : "ALTER TABLE \(table) ALTER COLUMN \(col) SET DEFAULT \(columnDefault(column.defaultValue));")
            }
        }

        for index in change.newIndexes {
            let cols = index.columns.map(quoteIdentifier).joined(separator: ", ")
            let name = index.name.isEmpty ? "" : quoteIdentifier(index.name) + " "
            let method = ["btree", "hash"].contains(index.method.lowercased()) ? " USING \(index.method.uppercased())" : ""
            statements.append("ALTER TABLE \(table) ADD \(index.isUnique ? "UNIQUE " : "")INDEX \(name)(\(cols))\(method);")
        }
        for fk in change.newForeignKeys {
            let name = fk.name.isEmpty ? "" : "CONSTRAINT \(quoteIdentifier(fk.name)) "
            statements.append("ALTER TABLE \(table) ADD \(name)FOREIGN KEY (\(fk.columns.map(quoteIdentifier).joined(separator: ", "))) "
                + "REFERENCES \(qualifiedName(fk.referencedTable)) (\(fk.referencedColumns.map(quoteIdentifier).joined(separator: ", "))) "
                + "ON UPDATE \(fk.onUpdate) ON DELETE \(fk.onDelete);")
        }
        return statements
    }

    public func statements(for request: CreateTableRequest) -> [String] {
        let table = quoteIdentifier(request.schema) + "." + quoteIdentifier(request.name)
        let columns = request.columns.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
        var lines = columns.map { "  " + columnDefinition($0) }
        let pk = columns.filter(\.isPrimaryKey).map { quoteIdentifier($0.name) }
        if !pk.isEmpty { lines.append("  PRIMARY KEY (\(pk.joined(separator: ", ")))") }
        let comment = request.comment.isEmpty ? "" : " COMMENT = \(quoteLiteral(request.comment))"
        return ["CREATE TABLE \(table) (\n\(lines.joined(separator: ",\n"))\n)\(comment);"]
    }

    public func dropStatement(for ref: ObjectRef, cascade: Bool) -> String {
        switch ref.kind {
        case .table, .materializedView, .foreignTable: "DROP TABLE \(qualifiedName(ref));"
        case .view: "DROP VIEW \(qualifiedName(ref));"
        case .function: "DROP FUNCTION \(qualifiedName(ref));"
        case .procedure: "DROP PROCEDURE \(qualifiedName(ref));"
        }
    }

    public func truncateStatement(for ref: ObjectRef, cascade: Bool) -> String {
        "TRUNCATE TABLE \(qualifiedName(ref));"
    }

    /// Schema compare is Postgres-only.
    public func schemaChanges(from source: SchemaSnapshot, to target: SchemaSnapshot) -> [SchemaChange] { [] }

    // MARK: Routines

    /// `SELECT f(…)` for a function. A procedure's OUT and INOUT parameters go through user
    /// variables named after them, which are selected after the CALL.
    public func callStatement(for routine: ObjectRef, parameters: [RoutineParameter], arguments: [RoutineArgument]) -> String {
        var inputs = arguments.makeIterator()
        var setup: [String] = []
        var outputs: [String] = []
        let values = parameters.enumerated().map { index, parameter -> String in
            let variable = "@" + quoteIdentifier(parameter.name.isEmpty ? "p\(index + 1)" : parameter.name)
            var value = "NULL"
            if parameter.isInput, case .value(let text) = inputs.next() ?? .null { value = quoteLiteral(text) }
            switch parameter.mode {
            case .out:
                outputs.append(variable)
                return variable
            case .inOut:
                setup.append("SET \(variable) = \(value);")
                outputs.append(variable)
                return variable
            default:
                return value
            }
        }
        let call = "\(qualifiedName(routine))(\(values.joined(separator: ", ")))"
        guard routine.kind == .procedure else { return "SELECT \(call);" }
        var lines = setup + ["CALL \(call);"]
        if !outputs.isEmpty { lines.append("SELECT \(outputs.joined(separator: ", "));") }
        return lines.joined(separator: "\n")
    }

    // MARK: Sessions

    /// START TRANSACTION READ ONLY doesn't stop DDL in MySQL (DDL commits first), but a read-only
    /// session does. The session's own setting is restored afterwards.
    public var beginReadOnlyStatements: [String] {
        ["SET @dbjoy_read_only = @@SESSION.transaction_read_only",
         "SET SESSION transaction_read_only = ON",
         "START TRANSACTION READ ONLY"]
    }

    public var endReadOnlyStatements: [String] {
        ["ROLLBACK", "SET SESSION transaction_read_only = @dbjoy_read_only"]
    }

    /// Applies to SELECT statements, the only ones MySQL can time out.
    public func statementTimeoutStatement(seconds: Int) -> String {
        "SET SESSION max_execution_time = \(seconds * 1000)"
    }

    // MARK: Vocabulary

    public var keywords: [String] {
        SQLKeywords.list + ["AUTO_INCREMENT", "CHARSET", "DESCRIBE", "DUPLICATE", "ENGINE", "IGNORE", "INTERVAL",
                            "MODIFY", "REGEXP", "SEPARATOR", "STRAIGHT_JOIN", "UNSIGNED", "USE", "ZEROFILL"]
    }

    public var functions: [String] {
        ["abs", "avg", "cast", "ceil", "char_length", "coalesce", "concat", "concat_ws", "convert", "count",
         "curdate", "current_date", "current_timestamp", "curtime", "date", "date_add", "date_format", "date_sub",
         "datediff", "day", "dayofweek", "dense_rank", "extract", "field", "find_in_set", "floor", "format",
         "from_unixtime", "greatest", "group_concat", "hex", "hour", "if", "ifnull", "instr", "json_arrayagg",
         "json_contains", "json_extract", "json_object", "json_objectagg", "json_set", "json_unquote", "lag",
         "last_insert_id", "lead", "least", "left", "length", "locate", "lower", "lpad", "ltrim", "max", "md5",
         "min", "minute", "month", "now", "nullif", "rand", "rank", "regexp_replace", "replace", "right",
         "round", "row_number", "rpad", "rtrim", "sha2", "str_to_date", "substring", "substring_index", "sum",
         "sysdate", "timestampdiff", "trim", "truncate", "unhex", "unix_timestamp", "upper", "utc_timestamp",
         "uuid", "uuid_to_bin", "bin_to_uuid", "week", "year"]
    }

    public var dataTypes: [String] {
        ["bigint", "binary", "bit", "blob", "boolean", "char", "date", "datetime", "decimal", "double", "enum",
         "float", "int", "json", "longblob", "longtext", "mediumblob", "mediumint", "mediumtext", "set",
         "smallint", "text", "time", "timestamp", "tinyblob", "tinyint", "tinytext", "varbinary", "varchar", "year"]
    }
}

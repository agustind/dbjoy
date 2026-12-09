import DBCore
@testable import MySQLDriver
import Testing

struct MySQLDialectTests {
    let d = MySQLDialect()
    let table = ObjectRef(schema: "shop", name: "my`table", kind: .table)

    @Test func quoting() {
        #expect(d.qualifiedName(table) == "`shop`.`my``table`")
        #expect(d.quoteLiteral("it's") == "'it''s'")
        // Backslashes mean different things depending on NO_BACKSLASH_ESCAPES; hex reads the same in both.
        #expect(d.quoteLiteral(#"C:\temp"#) == "_utf8mb4 X'433A5C74656D70'")
    }

    @Test func filtersEscapeLikeWithoutBackslashes() {
        let request = RowRequest(filters: [RowFilter(column: "name", op: .contains, value: "50%_off!"),
                                           RowFilter(column: "age", op: .greaterOrEqual, value: "18")],
                                 sort: [SortKey(column: "id", ascending: false)], limit: 100, offset: 200)
        #expect(d.selectStatement(for: table, request: request) ==
                "SELECT * FROM `shop`.`my``table` WHERE CAST(`name` AS CHAR) LIKE '%50!%!_off!!%' ESCAPE '!' "
                + "AND `age` >= '18' ORDER BY `id` DESC LIMIT 100 OFFSET 200")
        #expect(d.filterExpression(RowFilter(column: nil, op: .notContains, value: "x"), columns: ["a", "b"]) ==
                "(CAST(`a` AS CHAR) NOT LIKE '%x%' ESCAPE '!' AND CAST(`b` AS CHAR) NOT LIKE '%x%' ESCAPE '!')")
    }

    @Test func insertWithOnlyDefaults() {
        #expect(d.statement(for: .insert(values: [ColumnValue("id", .defaultValue)]), in: table)
                == "INSERT INTO `shop`.`my``table` () VALUES ();")
        #expect(d.statement(for: .update(key: [ColumnValue("id", .value("7"))], values: [ColumnValue("n", .null)]), in: table)
                == "UPDATE `shop`.`my``table` SET `n` = NULL WHERE `id` = '7';")
    }

    @Test func alterTableKeepsWholeColumnDefinitions() {
        let id = ColumnDefinition(name: "id", dataType: "int unsigned", isNullable: false, defaultValue: "AUTO_INCREMENT",
                                  isPrimaryKey: true, originalName: "id")
        let updated = ColumnDefinition(name: "updated_at", dataType: "timestamp", isNullable: true,
                                       defaultValue: "CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP", originalName: "updated_at")
        let status = ColumnDefinition(name: "status", dataType: "varchar(20)", defaultValue: "'new'", originalName: "status")
        let legacy = ColumnDefinition(name: "legacy", dataType: "text", originalName: "legacy")
        var newID = id
        newID.comment = "Row id"
        var newUpdated = updated
        newUpdated.dataType = "datetime"
        var newStatus = status
        newStatus.name = "state"
        newStatus.defaultValue = "pending"
        let added = ColumnDefinition(name: "token", dataType: "char(36)", isNullable: false, defaultValue: "uuid()")
        let change = TableSchemaChange(
            table: table, original: [id, updated, status, legacy], columns: [newID, newUpdated, newStatus, added],
            newIndexes: [IndexDefinition(name: "", columns: ["state"])], droppedIndexes: ["old_idx"],
            droppedConstraints: ["PRIMARY", "chk"])
        #expect(d.statements(for: change) == [
            "ALTER TABLE `shop`.`my``table` DROP PRIMARY KEY;",
            "ALTER TABLE `shop`.`my``table` DROP CONSTRAINT `chk`;",
            "DROP INDEX `old_idx` ON `shop`.`my``table`;",
            "ALTER TABLE `shop`.`my``table` DROP COLUMN `legacy`;",
            "ALTER TABLE `shop`.`my``table` MODIFY COLUMN `id` int unsigned NOT NULL AUTO_INCREMENT COMMENT 'Row id';",
            "ALTER TABLE `shop`.`my``table` MODIFY COLUMN `updated_at` datetime NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP;",
            "ALTER TABLE `shop`.`my``table` RENAME COLUMN `status` TO `state`;",
            "ALTER TABLE `shop`.`my``table` ALTER COLUMN `state` SET DEFAULT 'pending';",
            "ALTER TABLE `shop`.`my``table` ADD COLUMN `token` char(36) NOT NULL DEFAULT (uuid());",
            "ALTER TABLE `shop`.`my``table` ADD INDEX (`state`) USING BTREE;",
        ])
    }

    @Test func columnDefaults() {
        #expect(d.columnDefault("0") == "0")
        #expect(d.columnDefault("now()") == "now()")
        #expect(d.columnDefault("CURRENT_TIMESTAMP(3)") == "CURRENT_TIMESTAMP(3)")
        #expect(d.columnDefault("CURRENT_DATE") == "(CURRENT_DATE)")
        #expect(d.columnDefault("'a' || 'b'") == "('a' || 'b')")
        #expect(d.columnDefault("(uuid())") == "(uuid())")
        #expect(d.columnDefault("(1) + (2)") == "((1) + (2))")
        #expect(MySQLConnection.columnDefault("pending", dataType: "varchar", extra: "", generation: "") == "'pending'")
        #expect(MySQLConnection.columnDefault("uuid()", dataType: "char", extra: "DEFAULT_GENERATED", generation: "") == "(uuid())")
        #expect(MySQLConnection.columnDefault("CURRENT_TIMESTAMP", dataType: "timestamp",
                                              extra: "DEFAULT_GENERATED on update CURRENT_TIMESTAMP", generation: "")
                == "CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP")
        #expect(MySQLConnection.columnDefault(nil, dataType: "int", extra: "STORED GENERATED", generation: "(`a` * 2)")
                == "GENERATED ALWAYS AS ((`a` * 2)) STORED")
        #expect(MySQLConnection.enumValues("enum('a','it''s','')") == ["a", "it's", ""])
    }

    @Test func createTable() {
        let request = CreateTableRequest(schema: "shop", name: "t", columns: [
            ColumnDefinition(name: "id", dataType: "int", isNullable: false, defaultValue: "AUTO_INCREMENT", isPrimaryKey: true),
            ColumnDefinition(name: "note", dataType: "text", comment: "Free text"),
        ], comment: "Notes")
        #expect(d.statements(for: request) == ["""
            CREATE TABLE `shop`.`t` (
              `id` int NOT NULL AUTO_INCREMENT,
              `note` text NULL COMMENT 'Free text',
              PRIMARY KEY (`id`)
            ) COMMENT = 'Notes';
            """])
    }

    @Test func callingRoutines() {
        let parameters = [RoutineParameter(name: "n", type: "int"),
                          RoutineParameter(name: "total", type: "int", mode: .out),
                          RoutineParameter(name: "acc", type: "int", mode: .inOut)]
        let procedure = ObjectRef(schema: "shop", name: "p", kind: .procedure)
        #expect(d.callStatement(for: procedure, parameters: parameters, arguments: [.value("3"), .value("10")]) == """
            SET @`acc` = '10';
            CALL `shop`.`p`('3', @`total`, @`acc`);
            SELECT @`total`, @`acc`;
            """)
        let function = ObjectRef(schema: "shop", name: "f", kind: .function)
        #expect(d.callStatement(for: function, parameters: [RoutineParameter(name: "a", type: "int")], arguments: [.null])
                == "SELECT `shop`.`f`(NULL);")
    }

    @Test func bindsParametersOutsideQuotes() {
        #expect(MySQLClient.bind("SELECT '?', `a?`, ? FROM t WHERE x = ? AND y = 'it\\'s ?'", ["v'1", nil])
                == "SELECT '?', `a?`, 'v''1' FROM t WHERE x = NULL AND y = 'it\\'s ?'")
    }
}

// swift-tools-version: 6.0
import PackageDescription

// libpq is keg-only in Homebrew. Override with LIBPQ_PREFIX for other installs.
let libpqPrefix = Context.environment["LIBPQ_PREFIX"] ?? "/opt/homebrew/opt/libpq"
// libmysqlclient comes from Homebrew's keg-only mysql-client. Override with MYSQLCLIENT_PREFIX.
let mysqlClientPrefix = Context.environment["MYSQLCLIENT_PREFIX"] ?? "/opt/homebrew/opt/mysql-client"

let package = Package(
    name: "DBJoy",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "DBJoy", targets: ["DBJoy"]),
        .executable(name: "dbjoy-askpass", targets: ["AskPass"]),
        .executable(name: "dbjoy-mcp", targets: ["MCPBridge"]),
    ],
    targets: [
        .systemLibrary(name: "CLibPQ", path: "Sources/CLibPQ"),
        .systemLibrary(name: "CMySQL", path: "Sources/CMySQL"),
        .target(name: "DBCore"),
        .target(
            name: "PostgresDriver",
            dependencies: ["DBCore", "CLibPQ"],
            linkerSettings: [.unsafeFlags(["-L\(libpqPrefix)/lib"])]
        ),
        .target(
            name: "MySQLDriver",
            dependencies: ["DBCore", "CMySQL"],
            linkerSettings: [.unsafeFlags(["-L\(mysqlClientPrefix)/lib"])]
        ),
        .executableTarget(
            name: "DBJoy",
            dependencies: ["DBCore", "PostgresDriver", "MySQLDriver"]
        ),
        .executableTarget(name: "AskPass"),
        .executableTarget(name: "MCPBridge"),
        .testTarget(name: "DBCoreTests", dependencies: ["DBCore"]),
        .testTarget(name: "PostgresDriverTests", dependencies: ["PostgresDriver", "DBCore"]),
        .testTarget(name: "MySQLDriverTests", dependencies: ["MySQLDriver", "DBCore"]),
        .testTarget(name: "DBJoyTests", dependencies: ["DBJoy", "DBCore", "PostgresDriver"]),
    ]
)

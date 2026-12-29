// swift-tools-version:5.9
import PackageDescription

// The mailbox in Swift: Foundation, and the SQLite and zlib that the system has. Builds on macOS and Linux.
let package = Package(
    name: "post",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        .systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])]),
        .executableTarget(name: "post", dependencies: ["CSQLite", "CZlib"], path: "Sources/post"),
    ]
)

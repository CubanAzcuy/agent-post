import Foundation
import CSQLite

/// A mistake that is said in one line, as `post: ...`, and ends the command with 1.
struct Fail: Error { let text: String; init(_ text: String) { self.text = text } }

enum Val: Equatable {
    case null, int(Int64), real(Double), text(String), blob([UInt8])
    var int: Int { if case .int(let i) = self { return Int(i) }; if case .real(let d) = self { return Int(d) }; return 0 }
    var real: Double { if case .real(let d) = self { return d }; if case .int(let i) = self { return Double(i) }; return 0 }
    var text: String { if case .text(let s) = self { return s }; return "" }
    var blob: [UInt8]? { if case .blob(let b) = self { return b }; return nil }
    var isNull: Bool { self == .null }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One SQLite file. Every statement stands alone unless `writing` or an explicit begin holds them together.
final class Db {
    private var h: OpaquePointer?
    let path: String

    init(_ path: String) throws {
        self.path = path
        if sqlite3_open(path, &h) != SQLITE_OK { let why = said; sqlite3_close(h); throw Fail("the mail file can't be opened: \(why): \(path)") }
        sqlite3_busy_timeout(h, 10_000)
    }
    deinit { sqlite3_close(h) }
    /// How long a statement waits for another writer before it gives up.
    func patience(_ ms: Int32) { sqlite3_busy_timeout(h, ms) }
    func close() { sqlite3_close(h); h = nil }

    private var said: String { h.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "no memory" }
    var lastId: Int { Int(sqlite3_last_insert_rowid(h)) }
    var changes: Int { Int(sqlite3_changes(h)) }
    var inTransaction: Bool { sqlite3_get_autocommit(h) == 0 }

    /// Several statements, none with values.
    func script(_ sql: String) throws {
        if sqlite3_exec(h, sql, nil, nil, nil) != SQLITE_OK { throw Fail("the mail file: " + said) }
    }

    @discardableResult
    func run(_ sql: String, _ args: [Val] = []) throws -> [[Val]] {
        var st: OpaquePointer?
        if sqlite3_prepare_v2(h, sql, -1, &st, nil) != SQLITE_OK { throw Fail("the mail file: " + said) }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case .null: sqlite3_bind_null(st, n)
            case .int(let v): sqlite3_bind_int64(st, n, v)
            case .real(let v): sqlite3_bind_double(st, n, v)
            case .text(let s): sqlite3_bind_text(st, n, s, -1, transient)
            case .blob(let b): if b.isEmpty { sqlite3_bind_zeroblob(st, n, 0) } else { sqlite3_bind_blob(st, n, b, Int32(b.count), transient) }
            }
        }
        var rows: [[Val]] = []
        while true {
            let step = sqlite3_step(st)
            if step == SQLITE_DONE { break }
            if step != SQLITE_ROW { throw Fail("the mail file: " + said) }
            var row: [Val] = []
            for c in 0..<sqlite3_column_count(st) {
                switch sqlite3_column_type(st, c) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(st, c)))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(st, c)))
                case SQLITE_TEXT: row.append(.text(String(cString: sqlite3_column_text(st, c))))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(st, c))
                    if n == 0 { row.append(.blob([])) } else { row.append(.blob(Array(UnsafeRawBufferPointer(start: sqlite3_column_blob(st, c), count: n)))) }
                default: row.append(.null)
                }
            }
            rows.append(row)
        }
        return rows
    }

    func one(_ sql: String, _ args: [Val] = []) throws -> [Val]? { try run(sql, args).first }

    /// One writer at a time from the first read to the last write. Inside another `writing` it is part of that one.
    func writing<T>(_ work: () throws -> T) throws -> T {
        if inTransaction { return try work() }
        try run("begin immediate")
        do {
            let out = try work()
            try run("commit")
            return out
        } catch {
            try? run("rollback")
            throw error
        }
    }
}

func marks(_ n: Int) -> String { Array(repeating: "?", count: n).joined(separator: ",") }

import Foundation
#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite)
import CSQLite
#endif

public struct SQLiteError: Error, LocalizedError, Sendable {
    public let code: Int32
    public let message: String

    public var errorDescription: String? {
        "SQLite error (\(code)): \(message)"
    }
}

public enum SQLiteValue: Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// Thin, zero-dependency wrapper over macOS system `libsqlite3`.
/// Owned exclusively by `actor AgentThreadStore`; pointers never escape actor isolation.
public final class SQLiteDatabase {
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let busyTimeoutMilliseconds = 5000

    private var handle: OpaquePointer?
    public let fileURL: URL

    public init(fileURL: URL, readOnly: Bool = false) throws {
        self.fileURL = fileURL
        if !readOnly {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        var db: OpaquePointer?
        let mode = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let flags = mode | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(fileURL.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open database"
            if let db { sqlite3_close_v2(db) }
            throw SQLiteError(code: rc, message: msg)
        }
        self.handle = db

        do {
            try execute("PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds);")
            if readOnly { return }
            if try queryScalarInt("PRAGMA page_count;") == 0 {
                try execute("PRAGMA auto_vacuum = INCREMENTAL;")
            }
            try execute("PRAGMA journal_mode = WAL;")
            try execute("PRAGMA synchronous = NORMAL;")
            try execute("PRAGMA foreign_keys = ON;")
            enforcePrivatePermissions()
        } catch {
            sqlite3_close_v2(db)
            self.handle = nil
            throw error
        }
    }

    deinit {
        if let handle {
            sqlite3_close_v2(handle)
        }
    }

    public func enforcePrivatePermissions() {
        let fm = FileManager.default
        let paths = [
            fileURL.path,
            fileURL.path + "-wal",
            fileURL.path + "-shm",
        ]
        for path in paths where fm.fileExists(atPath: path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    public func execute(_ sql: String) throws {
        guard let handle else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? currentErrorMessage()
            if let errMsg { sqlite3_free(errMsg) }
            throw SQLiteError(code: rc, message: message)
        }
    }

    public func run(_ sql: String, bindings: [SQLiteValue] = []) throws {
        let stmt = try prepare(sql, bindings: bindings)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SQLiteError(code: rc, message: currentErrorMessage())
        }
    }

    public func query<T>(
        _ sql: String,
        bindings: [SQLiteValue] = [],
        mapRow: (SQLiteRow) throws -> T
    ) throws -> [T] {
        let stmt = try prepare(sql, bindings: bindings)
        defer { sqlite3_finalize(stmt) }

        var results: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try mapRow(SQLiteRow(statement: stmt)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SQLiteError(code: rc, message: currentErrorMessage())
            }
        }
        return results
    }

    public func queryScalarInt(_ sql: String, bindings: [SQLiteValue] = []) throws -> Int64? {
        let rows = try query(sql, bindings: bindings) { row in
            row.int64(0)
        }
        return rows.first
    }

    public func queryScalarString(_ sql: String, bindings: [SQLiteValue] = []) throws -> String? {
        let rows = try query(sql, bindings: bindings) { row in
            row.optionalString(0)
        }
        return rows.first ?? nil
    }

    public func withTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func withoutBusyWait(_ body: () throws -> Void) throws {
        try execute("PRAGMA busy_timeout = 0;")
        defer { try? execute("PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds);") }
        try body()
    }

    private func prepare(_ sql: String, bindings: [SQLiteValue]) throws -> OpaquePointer {
        guard let handle else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError(code: rc, message: currentErrorMessage())
        }

        do {
            for (index, value) in bindings.enumerated() {
                let paramIndex = Int32(index + 1)
                let bindRC: Int32
                switch value {
                case .null:
                    bindRC = sqlite3_bind_null(stmt, paramIndex)
                case let .integer(intVal):
                    bindRC = sqlite3_bind_int64(stmt, paramIndex, intVal)
                case let .real(doubleVal):
                    bindRC = sqlite3_bind_double(stmt, paramIndex, doubleVal)
                case let .text(strVal):
                    bindRC = strVal.withCString { cStr in
                        sqlite3_bind_text(stmt, paramIndex, cStr, -1, Self.transientDestructor)
                    }
                case let .blob(dataVal):
                    bindRC = dataVal.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(
                            stmt,
                            paramIndex,
                            rawBuf.baseAddress,
                            Int32(dataVal.count),
                            Self.transientDestructor
                        )
                    }
                }
                guard bindRC == SQLITE_OK else {
                    throw SQLiteError(code: bindRC, message: currentErrorMessage())
                }
            }
            return stmt
        } catch {
            sqlite3_finalize(stmt)
            throw error
        }
    }

    private func currentErrorMessage() -> String {
        guard let handle, let cStr = sqlite3_errmsg(handle) else {
            return "Unknown SQLite error"
        }
        return String(cString: cStr)
    }
}

public struct SQLiteRow {
    private let statement: OpaquePointer

    public init(statement: OpaquePointer) {
        self.statement = statement
    }

    public func isNull(_ index: Int32) -> Bool {
        sqlite3_column_type(statement, index) == SQLITE_NULL
    }

    public func int64(_ index: Int32) -> Int64 {
        sqlite3_column_int64(statement, index)
    }

    public func int(_ index: Int32) -> Int {
        Int(sqlite3_column_int64(statement, index))
    }

    public func bool(_ index: Int32) -> Bool {
        sqlite3_column_int64(statement, index) != 0
    }

    public func double(_ index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    public func optionalDouble(_ index: Int32) -> Double? {
        isNull(index) ? nil : sqlite3_column_double(statement, index)
    }

    public func string(_ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: ptr)
    }

    public func optionalString(_ index: Int32) -> String? {
        guard !isNull(index), let ptr = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: ptr)
    }
}

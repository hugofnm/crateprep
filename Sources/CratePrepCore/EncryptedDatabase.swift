import Foundation
import SQLCipher

/// A SQLite database, encrypted by rekordbox or in clear (without a key).
final class EncryptedDatabase {
    enum Value {
        case text(String), int(Int), null

        static func number(_ number: Int?) -> Value { number.map { .int($0) } ?? .null }
    }

    typealias Row = [String: String]

    private var handle: OpaquePointer?

    init(_ url: URL, key: String?) throws {
        // Without SQLITE_OPEN_CREATE: a missing database must not be replaced with an empty one.
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = message
            sqlite3_close_v2(handle)
            handle = nil
            throw RekordboxError.unreadable(message)
        }
        sqlite3_busy_timeout(handle, 3000)
        if let key { _ = try rows("PRAGMA key = '\(key)'") }
    }

    deinit { sqlite3_close_v2(handle) }

    private var message: String { handle.map { String(cString: sqlite3_errmsg($0)) } ?? "?" }

    private func failure() -> RekordboxError {
        [SQLITE_BUSY, SQLITE_LOCKED].contains(sqlite3_errcode(handle) & 0xFF) ? .busy : .unreadable(message)
    }

    /// A `NULL` value is absent from the row.
    func rows(_ sql: String, _ values: [Value] = []) throws -> [Row] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, place, text, -1, transient)
            case .int(let number): sqlite3_bind_int64(statement, place, Int64(number))
            case .null: sqlite3_bind_null(statement, place)
            }
        }
        var result: [Row] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                var row: Row = [:]
                for column in 0..<sqlite3_column_count(statement) {
                    guard let text = sqlite3_column_text(statement, column) else { continue }
                    row[String(cString: sqlite3_column_name(statement, column))] = String(cString: text)
                }
                result.append(row)
            case SQLITE_DONE: return result
            default: throw failure()
            }
        }
    }
}

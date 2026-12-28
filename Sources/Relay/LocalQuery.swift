import Darwin
import Foundation
import SQLite3

enum LocalQuery {
    /// A status poll never waits on the UI thread. Only SQLite lock contention is retryable.
    final class Poll {
        fileprivate(set) var locked = false
    }

    static func read<T>(
        _ file: URL, _ sql: String, since: Date? = nil, thread: String? = nil,
        poll: Poll? = nil, _ body: (OpaquePointer) throws -> T?
    ) rethrows -> T? {
        var code = SQLITE_OK
        func attempt(_ location: String, flags: Int32, _ body: (OpaquePointer) throws -> T?) rethrows -> T? {
            var db: OpaquePointer?, statement: OpaquePointer?
            defer {
                code = sqlite3_errcode(db)
                if code == SQLITE_BUSY || code == SQLITE_LOCKED { poll?.locked = true }
                sqlite3_finalize(statement)
                sqlite3_close(db)
            }
            guard sqlite3_open_v2(location, &db, flags, nil) == SQLITE_OK,
                sqlite3_busy_timeout(db, poll == nil ? 25 : 0) == SQLITE_OK,
                sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK,
                sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement
            else { return nil }
            if let since, sqlite3_bind_int64(statement, 1, Int64(since.timeIntervalSince1970 * 1000)) != SQLITE_OK {
                return nil
            }
            if let thread,
                sqlite3_bind_text(statement, 1, thread, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    != SQLITE_OK
            {
                return nil
            }
            return try body(statement)
        }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = try attempt(file.path, flags: flags, body)
        guard code == SQLITE_CANTOPEN else { return result }
        // Read-only SQLite may refuse a checkpointed WAL database after the last client closes.
        func checkpoint() -> stat? {
            var st = stat()
            for suffix in ["-wal", "-shm", "-journal"] {
                guard lstat(file.path + suffix, &st) == -1, errno == ENOENT else { return nil }
            }
            guard lstat(file.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid() else { return nil }
            return st
        }
        guard let before = checkpoint() else { return nil }
        let snapshot = try attempt(file.absoluteString + "?immutable=1", flags: flags | SQLITE_OPEN_URI, body)
        guard let after = checkpoint(), before.st_dev == after.st_dev, before.st_ino == after.st_ino,
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
            before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        else { return nil }
        return snapshot
    }
}

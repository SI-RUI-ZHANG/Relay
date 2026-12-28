import Darwin
import Foundation
import SQLite3

struct FailedTurn: Hashable, Sendable {
    let threadID, turnID: String
}

/// Scope one reader to a verified Desktop process, owner and Electron profile.
/// Activity can identify a candidate for recovery. It never grants permission to quit.
struct NativeTurns: Sendable {
    let home, profile: URL
    let accountID: String
    let since: Date

    struct Observation: Sendable {
        fileprivate(set) var launchID: String?
        fileprivate var observed = [String: Int64]()
        fileprivate(set) var active = Set<FailedTurn>()
        var threadIDs: Set<String> { Set(observed.keys) }
    }

    private var database: URL { home.appending(path: "sqlite/codex.db") }
    private var launchMS: Int64 { Int64(since.timeIntervalSince1970 * 1000) }
    private var nowMS: Int64 { Int64(Date.now.timeIntervalSince1970 * 1000) }

    func read(reusing previous: Observation = Observation()) -> Observation? {
        let sql = "SELECT profile,user_id,account_id,thread_id,launch_id,observed_at_ms FROM active_chat_turns"
        guard
            var sample = LocalQuery.read(
                database, sql,
                { s -> Observation? in
                    var result = Observation()
                    while true {
                        switch sqlite3_step(s) {
                        case SQLITE_DONE: return result
                        case SQLITE_ROW:
                            guard sqlite3_column_type(s, 5) == SQLITE_INTEGER else { return nil }
                            let stamp = sqlite3_column_int64(s, 5)
                            if stamp < launchMS { continue }
                            guard stamp <= nowMS, let path = text(s, 0),
                                path == profile.path || (path.hasPrefix("/tmp/") && "/private" + path == profile.path),
                                let user = text(s, 1), let space = text(s, 2),
                                !user.contains("/"), !space.contains("/"), user + "/" + space == accountID,
                                let thread = text(s, 3), UUID(uuidString: thread) != nil,
                                let launch = text(s, 4), result.launchID == nil || result.launchID == launch,
                                result.observed.updateValue(stamp, forKey: thread) == nil
                            else { return nil }
                            result.launchID = launch
                        default: return nil
                        }
                    }
                })
        else { return nil }
        for (thread, stamp) in sample.observed {
            // A write elsewhere in the WAL cannot change an already witnessed activity row.
            if previous.launchID == sample.launchID, previous.observed[thread] == stamp,
                let known = previous.active.first(where: { $0.threadID == thread })
            {
                sample.active.insert(known)
            } else if let row = latest(thread), row.completed == nil, row.started <= stamp {
                sample.active.insert(row.turn)
            }
        }
        return sample
    }

    /// Call again immediately before submitting a previously observed failure.
    func latestFailure(for turn: FailedTurn) -> Bool {
        guard let row = latest(turn.threadID) else { return false }
        return row.turn == turn && row.exhausted
    }

    private struct Row {
        let turn: FailedTurn
        let started: Int64
        let completed: Int64?
        let exhausted: Bool
        let path: String
    }

    private func latest(_ thread: String) -> Row? {
        let meta = """
            SELECT rollout_path FROM threads WHERE id=? AND archived=0 AND thread_source='user'
            AND attached_thread_parent_id IS NULL AND history_mode='paginated'
            """
        guard
            let path = LocalQuery.read(
                home.appending(path: "state_5.sqlite"), meta, thread: thread,
                { s -> String? in
                    guard sqlite3_step(s) == SQLITE_ROW, let value = text(s, 0), sqlite3_step(s) == SQLITE_DONE else {
                        return nil
                    }
                    return value
                })
        else { return nil }

        // Filter only after ordering. A successful or interrupted successor supersedes a limit.
        let sql = """
            SELECT turn_id,root_turn_id,started_at,completed_at,status,json_extract(error_json,'$.codexErrorInfo')
            FROM thread_turns WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
            """
        return LocalQuery.read(home.appending(path: "thread_history_1.sqlite"), sql, thread: thread) { s -> Row? in
            guard sqlite3_step(s) == SQLITE_ROW, let id = text(s, 0), id == text(s, 1),
                // UUIDv7 disambiguates a prior or later turn in the same integer second.
                let uuid = UUID(uuidString: id), uuid.uuid.6 >> 4 == 7,
                let start = Int64(id.prefix(13).filter { $0 != "-" }, radix: 16),
                start >= launchMS, start <= nowMS, sqlite3_column_type(s, 2) == SQLITE_INTEGER
            else { return nil }
            // The engine can allocate the UUID just before the clock ticks into the recorded start second.
            let recorded = sqlite3_column_int64(s, 2)
            guard recorded >= start / 1000, recorded <= nowMS / 1000 else { return nil }
            let turn = FailedTurn(threadID: thread, turnID: id)
            if text(s, 4) == "inProgress", sqlite3_column_type(s, 3) == SQLITE_NULL {
                return Row(turn: turn, started: start, completed: nil, exhausted: false, path: path)
            }
            let status = text(s, 4)
            let exhausted = status == "failed" && text(s, 5) == "usageLimitExceeded"
            guard exhausted || status == "completed" || status == "interrupted",
                sqlite3_column_type(s, 3) == SQLITE_INTEGER
            else { return nil }
            let end = sqlite3_column_int64(s, 3)
            guard end >= recorded, end <= nowMS / 1000 else { return nil }
            return Row(turn: turn, started: start, completed: end, exhausted: exhausted, path: path)
        }
    }

    enum Outcome: Equatable { case retry, finished, limit(FailedTurn) }

    func outcome(in sample: Observation, threadID: String, registeredAt: Int64 = 0) -> Outcome {
        guard let stamp = sample.observed[threadID], let row = latest(threadID), row.started <= stamp,
            let end = row.completed, end >= stamp / 1000
        else { return .retry }
        if sample.active.contains(row.turn) {
            return row.exhausted ? .limit(row.turn) : .finished
        }
        // History can still show a predecessor when activity starts. Require independent timing evidence.
        let threshold = max(stamp, registeredAt)
        guard row.exhausted, end >= threshold / 1000 else { return .retry }
        return end > threshold / 1000 || confirms(row, after: threshold) ? .limit(row.turn) : .retry
    }

    private func confirms(_ row: Row, after stamp: Int64) -> Bool {
        let path = URL(fileURLWithPath: row.path).resolvingSymlinksInPath()
        guard path.path.hasPrefix(home.appending(path: "sessions").resolvingSymlinksInPath().path + "/"),
            path.lastPathComponent.hasSuffix("-" + row.turn.threadID + ".jsonl")
        else { return false }
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_nlink == 1, info.st_size > 0
        else { return false }
        let size = min(Int(info.st_size), 8192)
        var bytes = [UInt8](repeating: 0, count: size)
        guard pread(fd, &bytes, size, info.st_size - off_t(size)) == size,
            bytes.last == 10, lseek(fd, 0, SEEK_END) == info.st_size,
            off_t(size) == info.st_size || bytes.dropLast().contains(10),
            let line = bytes.split(separator: 10).last,
            let event = try? JSONDecoder().decode(JSON.self, from: Data(line)),
            event["type"].text == "event_msg", event["payload"]["type"].text == "task_complete",
            event["payload"]["turn_id"].text == row.turn.turnID,
            event["payload"]["root_turn_id"].text == row.turn.turnID,
            event["payload"]["error"]["codex_error_info"].text == "usage_limit_exceeded",
            let raw = event["timestamp"].text,
            let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)
        else { return false }
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        return ms > stamp && ms <= nowMS && ms / 1000 == row.completed
    }

    private func text(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(s, i) == SQLITE_TEXT, let p = sqlite3_column_text(s, i) else { return nil }
        let bytes = UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, i)))
        guard !bytes.isEmpty, !bytes.contains(0) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }
}

extension NativeTurns {
    /// Cancel on a process, account or preference change. No idle timer or engine connection.
    @MainActor
    func monitor(_ receive: @escaping @MainActor @Sendable (FailedTurn) -> Void) -> Task<Void, Never> {
        let registeredAt = nowMS
        return Task.detached(priority: .utility) {
            let (events, wake) = AsyncStream<Signal>.makeStream(bufferingPolicy: .bufferingNewest(1))
            var sources = [String: Subscription]()
            defer { sources.values.forEach { $0.source.cancel() }; wake.finish() }
            var launch: String?
            var previous = Observation()
            var pending = [String: (Observation, ContinuousClock.Instant)]()
            var delivered = [String: String]()
            var nextRetry = ContinuousClock.now
            wake.yield(.changed)
            for await signal in events {
                guard !Task.isCancelled else { break }
                self.watch(&sources, wake)
                let snapshot = self.read(reusing: previous)
                // A WAL write notification can precede commit. Recheck an unchanged sample once.
                if signal == .changed, snapshot == nil || snapshot?.observed == previous.observed {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(3)) {
                        wake.yield(.retry)
                    }
                }
                // Activity rows can disappear together before the individual histories commit.
                defer {
                    if !pending.isEmpty && ContinuousClock.now >= nextRetry {
                        pending = pending.filter { $0.value.1 > .now }
                        if !pending.isEmpty {
                            nextRetry = .now.advanced(by: .milliseconds(100))
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(110)) {
                                wake.yield(.retry)
                            }
                        }
                    }
                }
                guard let current = snapshot else { continue }
                if let token = current.launchID {
                    guard launch == nil || token == launch else { return }
                    launch = token
                }
                for thread in current.threadIDs { pending[thread] = nil }
                let ended = previous.threadIDs.subtracting(current.threadIDs)
                for thread in ended {
                    pending[thread] = (previous, .now.advanced(by: .seconds(1)))
                }
                previous = current
                var endedFailures = [FailedTurn]()
                for (thread, (sample, _)) in pending {
                    switch self.outcome(in: sample, threadID: thread, registeredAt: registeredAt) {
                    case .retry: continue
                    case .finished: break
                    case .limit(let turn):
                        if delivered[thread] != turn.turnID {
                            delivered[thread] = turn.turnID
                            endedFailures.append(turn)
                        }
                    }
                    pending[thread] = nil
                }
                if !endedFailures.isEmpty {
                    await MainActor.run { [endedFailures] in
                        guard !Task.isCancelled else { return }
                        for turn in endedFailures { receive(turn) }
                    }
                }
            }
        }
    }

    private enum Signal: Sendable { case changed, retry }
    private typealias Subscription = (inode: ino_t, source: DispatchSourceFileSystemObject)

    private func watch(_ sources: inout [String: Subscription], _ wake: AsyncStream<Signal>.Continuation) {
        // Keep subscriptions open. Checkpoints and startup can replace or create the WAL.
        let dir = database.deletingLastPathComponent().path
        let paths =
            FileManager.default.fileExists(atPath: dir) ? [dir, database.path, database.path + "-wal"] : [home.path]
        for (path, entry) in sources {
            var info = stat()
            if paths.contains(path), lstat(path, &info) == 0, info.st_ino == entry.inode { continue }
            sources.removeValue(forKey: path)?.source.cancel()
        }
        for path in paths where sources[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            var info = stat()
            guard fstat(fd, &info) == 0 else { close(fd); continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke])
            source.setEventHandler { wake.yield(.changed) }
            source.setCancelHandler { close(fd) }
            source.activate()
            sources[path] = (info.st_ino, source)
        }
    }
}

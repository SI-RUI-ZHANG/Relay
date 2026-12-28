import Foundation
import SQLite3
import Testing
@testable import Relay

struct TurnFiles {
    // Synthetic UUIDv7 values preserve the millisecond ordering in these fixtures.
    static let first = FailedTurn(
        threadID: "01a2b670-6caa-7001-8000-000000000001", turnID: "01a2b670-6cb6-7002-8000-000000000002")
    static let fast = FailedTurn(
        threadID: "01a2b670-6d71-7003-8000-000000000003", turnID: "01a2b670-6de9-7004-8000-000000000004")
    let root: URL
    let turn: FailedTurn
    let reader: NativeTurns

    init(_ root: URL, fast: Bool = false) throws {
        self.root = root
        turn = fast ? Self.fast : Self.first
        reader = NativeTurns(
            home: root.appending(path: "home"), profile: root.appending(path: "ui"),
            accountID: "lab-A/local-A", since: Date(timeIntervalSince1970: 1_798_357_150))
        try LocalFiles.directory(activity.deletingLastPathComponent())
        try LocalFiles.directory(rollout.deletingLastPathComponent())
    }

    var activity: URL { reader.home.appending(path: "sqlite/codex.db") }
    var history: URL { reader.home.appending(path: "thread_history_1.sqlite") }
    var state: URL { reader.home.appending(path: "state_5.sqlite") }
    var rollout: URL { reader.home.appending(path: "sessions/rollout-\(turn.threadID).jsonl") }
    var stamp: Int64 { turn == Self.fast ? 1_798_357_151_240 : 1_798_357_150_925 }
    var insert: String {
        "INSERT INTO active_chat_turns VALUES('\(reader.profile.path)','lab-A','local-A','\(turn.threadID)','live',\(stamp));"
    }
    var failure: String {
        #"UPDATE thread_turns SET status='failed',completed_at=1798357151,error_json='{"codexErrorInfo":"usageLimitExceeded"}';"#
    }

    func write(_ file: URL, _ sql: String, during: () throws -> Void = {}) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
        try #require(sqlite3_busy_timeout(db, 1000) == SQLITE_OK)
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try during()
    }

    func seed() throws {
        try write(
            activity,
            """
            CREATE TABLE active_chat_turns(profile TEXT,user_id TEXT,account_id TEXT,thread_id TEXT,
                launch_id TEXT,observed_at_ms INTEGER);
            INSERT INTO active_chat_turns VALUES('old','prior','old','retired','old',1798357149999);
            """)
        try write(
            state,
            """
            CREATE TABLE threads(id TEXT PRIMARY KEY,rollout_path TEXT,history_mode TEXT,thread_source TEXT,
                archived INTEGER,attached_thread_parent_id TEXT);
            INSERT INTO threads VALUES('\(turn.threadID)','\(rollout.path)','paginated','user',0,NULL);
            """)
        try write(
            history,
            """
            CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,root_turn_id TEXT,started_at INTEGER,
                completed_at INTEGER,status TEXT,error_json TEXT,rollout_ordinal INTEGER);
            INSERT INTO thread_turns VALUES('\(turn.threadID)','\(turn.turnID)','\(turn.turnID)',\(stamp / 1000),
                NULL,'inProgress',NULL,1);
            """)
    }

    func completion(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
        return """
            {"timestamp":"\(iso)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\(turn.turnID)",
            "root_turn_id":"\(turn.turnID)","error":{"codex_error_info":"usage_limit_exceeded"}}}
            """.replacingOccurrences(of: "\n", with: "") + "\n"
    }
}

@Test func nativeTurnRequiresCurrentDesktopOwnerAndLaunch() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    #expect(f.reader.read() == nil)
    #expect(!FileManager.default.fileExists(atPath: f.activity.path))
    try f.seed()
    let idle = try #require(f.reader.read())
    #expect(idle.threadIDs.isEmpty && idle.active.isEmpty)
    try f.write(f.history, f.failure)
    #expect(f.reader.outcome(in: idle, threadID: f.turn.threadID) == .retry)
    try f.write(f.activity, f.insert)
    for change in [
        "profile='/other'", "user_id='lab-B'", "account_id='local-B'", "thread_id='bad'", "launch_id=''",
        "observed_at_ms='bad'", "observed_at_ms=NULL", "observed_at_ms=9999999999999",
    ] {
        try f.write(f.activity, "BEGIN; UPDATE active_chat_turns SET \(change) WHERE launch_id='live'; COMMIT;")
        #expect(f.reader.read() == nil)
        try f.write(f.activity, "DELETE FROM active_chat_turns;" + f.insert)
    }
    try f.write(f.activity, "BEGIN EXCLUSIVE;") { #expect(f.reader.read() == nil) }
    let other = f.insert.replacingOccurrences(of: f.turn.threadID, with: TurnFiles.fast.threadID)
    try f.write(f.activity, other.replacingOccurrences(of: "live", with: "separate"))
    #expect(f.reader.read() == nil)
    try f.write(f.activity, "UPDATE active_chat_turns SET launch_id='live';")
    #expect(f.reader.read()?.threadIDs == [f.turn.threadID, TurnFiles.fast.threadID])
}

@Test func nativeLimitRequiresLatestTypedRootAndRechecksBeforeSubmission() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    try f.write(f.activity, f.insert)
    let sample = try #require(f.reader.read())
    #expect(sample.launchID == "live" && sample.active == [f.turn])
    #expect(!f.reader.latestFailure(for: f.turn))
    try f.write(f.activity, "DELETE FROM active_chat_turns;")
    try f.write(f.history, f.failure)
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .limit(f.turn))
    #expect(f.reader.latestFailure(for: f.turn))
    for change in [
        "archived=1", "attached_thread_parent_id='owner'", "thread_source='subagent'", "history_mode='legacy'",
    ] {
        try f.write(f.state, "UPDATE threads SET \(change);")
        #expect(!f.reader.latestFailure(for: f.turn))
        try f.write(
            f.state,
            "UPDATE threads SET archived=0,attached_thread_parent_id=NULL,thread_source='user',history_mode='paginated';"
        )
    }
    for change in [
        "completed_at=NULL", "status='interrupted'", "error_json='bad'", "status='completed'",
        #"error_json='{"codexErrorInfo":"other","message":"usageLimitExceeded"}'"#,
    ] {
        try f.write(f.history, "UPDATE thread_turns SET \(change);")
        #expect(!f.reader.latestFailure(for: f.turn))
        try f.write(f.history, f.failure)
    }
    try f.write(f.history, "BEGIN EXCLUSIVE;") { #expect(!f.reader.latestFailure(for: f.turn)) }
    try f.write(f.history, "UPDATE thread_turns SET root_turn_id='parent';")
    #expect(!f.reader.latestFailure(for: f.turn))
    try f.write(
        f.history,
        """
        UPDATE thread_turns SET root_turn_id=turn_id;
        INSERT INTO thread_turns VALUES('\(f.turn.threadID)','\(TurnFiles.fast.turnID)','\(TurnFiles.fast.turnID)',
            1798357151,1798357151,'completed',NULL,20);
        """)
    #expect(!f.reader.latestFailure(for: f.turn))
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .retry)
    let next = FailedTurn(threadID: f.turn.threadID, turnID: TurnFiles.fast.turnID)
    try f.write(f.history, f.failure)
    #expect(f.reader.latestFailure(for: next))

}

@Test func uuidAllocationAndRecordedStartCanStraddleASecond() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    let turn = FailedTurn(threadID: f.turn.threadID, turnID: "01a2b670-6d17-7002-8000-000000000002")
    try f.write(
        f.history,
        "UPDATE thread_turns SET turn_id='\(turn.turnID)',root_turn_id='\(turn.turnID)',started_at=1798357151")
    try f.write(f.activity, f.insert)
    #expect(f.reader.read()?.active.isEmpty == true)
    try f.write(f.activity, "UPDATE active_chat_turns SET observed_at_ms=1798357151001 WHERE launch_id='live'")
    let sample = try #require(f.reader.read())
    #expect(sample.active == [turn])
    try f.write(f.history, f.failure)
    #expect(f.reader.outcome(in: sample, threadID: turn.threadID) == .limit(turn))
    #expect(f.reader.latestFailure(for: turn))
    for invalid in [1798357149, 1798357152] {
        try f.write(f.history, "UPDATE thread_turns SET started_at=\(invalid)")
        #expect(!f.reader.latestFailure(for: turn))
    }
}

@Test func onlyConfirmedTerminalTurnsRetireTheActivityWitness() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    try f.write(f.activity, f.insert)
    let original = try #require(f.reader.read())
    try f.write(f.history, "BEGIN EXCLUSIVE;") {
        #expect(f.reader.read(reusing: original)?.active == [f.turn])
        #expect(f.reader.outcome(in: original, threadID: f.turn.threadID) == .retry)
        try f.write(f.activity, "UPDATE active_chat_turns SET observed_at_ms=observed_at_ms+1 WHERE launch_id='live'")
        #expect(f.reader.read(reusing: original)?.active.isEmpty == true)
    }
    for status in ["completed", "interrupted"] {
        try f.write(f.history, "UPDATE thread_turns SET status='\(status)',completed_at=1798357151")
        #expect(f.reader.outcome(in: original, threadID: f.turn.threadID) == .finished)
        #expect(!f.reader.latestFailure(for: f.turn))
    }
}

@Test func lateHistoryMustProveItsOwnTurnWhenTheActivityStillShowsItsPredecessor() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root, fast: true)
    try f.seed()
    let prior = TurnFiles.first.turnID
    try f.write(f.history, "UPDATE thread_turns SET turn_id='\(prior)',root_turn_id='\(prior)',started_at=1798357150")
    try f.write(f.activity, f.insert)
    let original = try #require(f.reader.read())
    try #require(original.active == [FailedTurn(threadID: f.turn.threadID, turnID: prior)])
    try f.write(
        f.history,
        "INSERT INTO thread_turns VALUES('\(f.turn.threadID)','\(f.turn.turnID)','\(f.turn.turnID)',1798357151,NULL,'inProgress',NULL,2)"
    )
    let sample = try #require(f.reader.read(reusing: original))
    try f.write(f.history, f.failure)
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .retry)
    try Data(f.completion(f.stamp + 40).utf8).write(to: f.rollout)
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .limit(f.turn))
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID, registeredAt: f.stamp + 50) == .retry)
}

@Test func sameSecondFastLimitRequiresMatchingClosedTailAfterDesktopObservation() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root, fast: true)
    try f.seed()
    try f.write(f.history, f.failure)
    try f.write(f.activity, f.insert)
    let sample = try #require(f.reader.read())
    #expect(sample.active.isEmpty)
    let valid = f.completion(f.stamp + 40)
    for invalid in [
        f.completion(f.stamp - 1), f.completion(f.stamp), valid + "{", valid + "{}\n",
        valid.replacingOccurrences(of: "usage_limit_exceeded", with: "other"),
        valid.replacingOccurrences(of: f.turn.turnID, with: TurnFiles.first.turnID),
        valid.replacingOccurrences(of: "task_complete", with: "turn_aborted"),
    ] {
        try Data(invalid.utf8).write(to: f.rollout)
        #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .retry)
    }
    try Data((String(repeating: "x", count: 16_384) + "\n" + valid).utf8).write(to: f.rollout)
    #expect(f.reader.outcome(in: sample, threadID: f.turn.threadID) == .limit(f.turn))
    try f.write(f.activity, "UPDATE active_chat_turns SET observed_at_ms=1798357151150 WHERE launch_id='live';")
    let older = try #require(f.reader.read())
    #expect(f.reader.outcome(in: older, threadID: f.turn.threadID) == .retry)
}

@Test @MainActor func nativeTurnWatchSeesWALTransitionOnceAndCancels() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    var db: OpaquePointer?
    try #require(sqlite3_open(f.activity.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    try #require(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
    var delivered = [FailedTurn]()
    let task = f.reader.monitor { delivered.append($0) }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(50))
    try f.write(f.activity, f.insert)
    try await Task.sleep(for: .milliseconds(100))
    #expect(delivered.isEmpty)
    try f.write(f.activity, "DELETE FROM active_chat_turns;")
    try await Task.sleep(for: .milliseconds(20))
    try f.write(f.history, f.failure)
    for _ in 0..<100 where delivered.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(delivered == [f.turn])
    try f.write(f.activity, f.insert)
    try await Task.sleep(for: .milliseconds(80))
    try f.write(f.activity, "DELETE FROM active_chat_turns;")
    try await Task.sleep(for: .milliseconds(150))
    task.cancel()
    await task.value
    #expect(delivered == [f.turn])
}

@Test @MainActor func nativeTurnWatchIgnoresAlreadyFailedTurnClearedAfterRegistration() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    try f.write(f.history, f.failure)
    try f.write(f.activity, f.insert)
    var delivered = [FailedTurn]()
    let task = f.reader.monitor { delivered.append($0) }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(100))
    try f.write(f.activity, "DELETE FROM active_chat_turns;")
    try await Task.sleep(for: .milliseconds(180))
    task.cancel()
    await task.value
    #expect(delivered.isEmpty)
}

@Test(arguments: [true, false]) @MainActor func oneActivityCommitCanPrecedeTwoDifferentHistoryCommits(contended: Bool)
    async throws
{
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let f = try TurnFiles(root)
    try f.seed()
    let second = TurnFiles.fast
    try f.write(
        f.state,
        "INSERT INTO threads SELECT '\(second.threadID)',rollout_path,history_mode,thread_source,archived,attached_thread_parent_id FROM threads LIMIT 1"
    )
    try f.write(
        f.history,
        "INSERT INTO thread_turns VALUES('\(second.threadID)','\(second.turnID)','\(second.turnID)',1798357151,NULL,'inProgress',NULL,1)"
    )
    try f.write(
        f.activity,
        f.insert
            + f.insert.replacingOccurrences(of: f.turn.threadID, with: second.threadID).replacingOccurrences(
                of: "1798357150925", with: "1798357151500"))
    var seen = [FailedTurn]()
    let task = f.reader.monitor { seen.append($0) }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(150))
    try f.write(f.activity, "DELETE FROM active_chat_turns;")
    try f.write(f.history, f.failure.dropLast() + " WHERE thread_id='\(f.turn.threadID)';")
    var lock: OpaquePointer?
    defer { sqlite3_close(lock) }
    if contended {
        for _ in 0..<40 where seen.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(seen == [f.turn])
        try #require(sqlite3_open(f.history.path, &lock) == SQLITE_OK)
        try #require(sqlite3_busy_timeout(lock, 1000) == SQLITE_OK)
        try #require(sqlite3_exec(lock, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
    }
    try await Task.sleep(for: .milliseconds(260))
    if contended { try #require(sqlite3_exec(lock, "COMMIT", nil, nil, nil) == SQLITE_OK) }
    try f.write(f.history, f.failure)
    for _ in 0..<100 where seen.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(seen.count == 2 && Set(seen) == [f.turn, second])
}

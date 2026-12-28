import Foundation
import SQLite3
import Testing
@testable import Relay

@Test func restartOnlyChecksActiveChatsFromThisLaunch() throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let launch = Date(timeIntervalSince1970: 500)
    #expect(Activity.read(home: home, since: launch) == .unknown)
    func write(_ file: String, _ sql: String) throws {
        let url = home.appending(path: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    let chats = "sqlite/codex.db"
    try write(
        chats,
        "CREATE TABLE active_chat_turns(thread_id TEXT, observed_at_ms INTEGER); INSERT INTO active_chat_turns VALUES ('old',499999);"
    )
    #expect(Activity.read(home: home, since: launch) == .clear)
    try write("queue_1.sqlite", "CREATE TABLE queued_items(id TEXT); INSERT INTO queued_items VALUES ('queued');")
    try write("goals_1.sqlite", "CREATE TABLE thread_goals(status TEXT); INSERT INTO thread_goals VALUES ('active');")
    #expect(Activity.read(home: home, since: launch) == .clear)
    try write(chats, "INSERT INTO active_chat_turns VALUES ('a',500000), ('b',500001);")
    #expect(Activity.read(home: home, since: launch) == .busy)
    try write(chats, "DELETE FROM active_chat_turns WHERE observed_at_ms = 500001;")
    #expect(Activity.read(home: home, since: launch) == .busy)
    try write(chats, "DELETE FROM active_chat_turns;")
    #expect(Activity.read(home: home, since: launch) == .clear)
}

@Test func ownerRouteIsScopedAndUsesOnlyLocalThreadIDs() throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let thread = UUID().uuidString.lowercased()
    let key = try #require(OwnerSnapshot.digest("user/space"))
    let file = home.appending(path: ".codex-global-state.sqlite")
    var db: OpaquePointer?
    try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func write(_ sql: String) throws { try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
    try write(
        """
        PRAGMA journal_mode=WAL;
        CREATE TABLE settings(scope TEXT,key TEXT,value TEXT);
        INSERT INTO settings VALUES('global','electron-renderer-content-owner','"\(key)"'),
          ('electron-owner-atoms:other','desktop-last-route-v1','"/local/not-ours"'),
          ('electron-owner-atoms:\(key)','desktop-last-route-v1','{"route":"/local/\(thread)?hostId=local"}'),
          ('electron-owner-atoms:\(key)','local-document-identity','{"userId":"user","accountId":"space"}');
        """)
    let owner = try OwnerSnapshot.read(home)
    #expect(owner.matches("user/space") && !owner.matches("user/other"))
    #expect(owner.route == thread && !owner.queued)
    try write("INSERT INTO settings VALUES('global','queued-follow-ups','[1]');")
    #expect(try OwnerSnapshot.read(home).queued)
    let empty = UUID().uuidString
    try write(
        """
        UPDATE settings SET value='{"\(thread)":[{"text":"draft"}],"\(empty)":[]}' WHERE key='queued-follow-ups';
        """)
    let queued = try OwnerSnapshot.read(home)
    #expect(queued.queued && queued.hasPendingInput(thread) && !queued.hasPendingInput(empty))
    try write("UPDATE settings SET value='{}' WHERE key='queued-follow-ups';")
    try write(
        #"UPDATE settings SET value='{"userId":"other","accountId":"space"}' WHERE key='local-document-identity';"#)
    #expect(try !OwnerSnapshot.read(home).matches("user/space"))
    for value in [
        "/local/" + thread + "?hostId=remote", "/local/" + thread + "/extra", "/local/wrong", "/cloud/" + thread,
    ] {
        #expect(OwnerSnapshot.localThread(value) == nil)
    }
    #expect(Route(thread: thread).arguments == ["codex://threads/" + thread])
    #expect(Route(thread: thread).wakeURL?.absoluteString == "codex://threads/wake/" + thread)
    #expect(Route(thread: "../../").arguments.isEmpty)
}

@Test func liveAndCheckpointedHistoryStayReadOnly() throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let live = home.appending(path: "running.sqlite")
    let cold = home.appending(path: "closed ?#.sqlite")
    var db: OpaquePointer?
    try #require(sqlite3_open(live.path, &db) == SQLITE_OK)
    try #require(
        sqlite3_exec(
            db, "PRAGMA journal_mode=WAL; CREATE TABLE counters(v INTEGER); INSERT INTO counters VALUES(1);", nil, nil,
            nil) == SQLITE_OK)
    func count(_ path: URL) -> Int32? {
        LocalQuery.read(path, "SELECT v FROM counters") {
            sqlite3_step($0) == SQLITE_ROW ? sqlite3_column_int($0, 0) : nil
        }
    }
    #expect(count(live) == 1)
    try #require(sqlite3_exec(db, "UPDATE counters SET v=2", nil, nil, nil) == SQLITE_OK)
    #expect(count(live) == 2)
    try #require(sqlite3_close(db) == SQLITE_OK)
    try FileManager.default.copyItem(at: live, to: cold)
    let before = try Data(contentsOf: cold)
    #expect(count(cold) == 2)
    #expect(try Data(contentsOf: cold) == before)
}

@Test func queueCheckIgnoresUnrelatedThreadsAndRejectsQueuedTarget() throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let thread = UUID().uuidString.lowercased()
    let path = home.appending(path: "queue_1.sqlite").path
    var db: OpaquePointer?
    try #require(sqlite3_open(path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    try #require(
        sqlite3_exec(
            db, "CREATE TABLE queued_items(thread_id TEXT); INSERT INTO queued_items VALUES ('other')", nil, nil, nil)
            == SQLITE_OK)
    #expect(Activity.queueClear(home: home, thread: thread))
    try #require(sqlite3_exec(db, "INSERT INTO queued_items VALUES ('\(thread)')", nil, nil, nil) == SQLITE_OK)
    #expect(!Activity.queueClear(home: home, thread: thread))
}

@Test @MainActor func legacyLoginDirectoryIsNeverTheDesktopHome() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let shared = home.appending(path: ".codex").resolvingSymlinksInPath()
    let login = LocalFiles.support.appending(path: "Usage-" + UUID().uuidString)
    #expect(Desktop.sharedHome(configured: nil) == shared)
    #expect(Desktop.sharedHome(configured: login.path) == shared)
    let custom = home.appending(path: "custom-codex").resolvingSymlinksInPath()
    #expect(Desktop.sharedHome(configured: custom.path) == custom)
}

private enum Contention: CaseIterable { case released, cancelled, newProcess, timeout }

@Test(arguments: Contention.allCases)
@MainActor private func lockedPollDoesNotAuthorizeOrForgetASwitch(_ outcome: Contention) async throws {
    let home = try scratch()
    defer { try? FileManager.default.removeItem(at: home) }
    let db = try Accounts(root: home)
    let a = try usageLink("A"), b = try usageLink("B")
    try db.add(a)
    try db.add(b)
    let digest = try #require(OwnerSnapshot.digest(a.id))
    var writer: OpaquePointer?
    try #require(sqlite3_open(home.appending(path: ".codex-global-state.sqlite").path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    func write(_ sql: String) throws { try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK) }
    try write(
        """
        PRAGMA journal_mode=DELETE;
        CREATE TABLE settings(scope TEXT,key TEXT,value TEXT);
        INSERT INTO settings VALUES('global','electron-renderer-content-owner','"\(digest)"');
        """)
    var process = DesktopProcess(pid: 7001, launch: .now)
    var quit = false
    let desktop = Desktop(
        state: { .running(process) }, check: { _, _ in .busy },
        quit: { _, _ in
            quit = true; return false
        }, launch: { _, _ in throw Relay.Issue.busy },
        pause: { try await Task.sleep(for: .milliseconds(10)) },
        attached: { $0 == process && $1 == home }, home: home)
    let menu = MenuModel(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
    menu.configure(db, quota: QuotaSession(root: home, cli: home), desktop: desktop)
    await menu.refreshActivity()
    menu.choose(menu.rows[1])
    let job = try #require(menu.selection)
    try write("BEGIN EXCLUSIVE")
    await menu.refreshActivity()
    #expect(menu.selected == a.id && menu.active == a.id && menu.requested == b.id)
    switch outcome {
    case .released:
        try write("ROLLBACK")
        try await Task.sleep(for: .milliseconds(150))
        #expect(menu.selected == a.id && menu.requested == b.id && menu.notice == nil)
        menu.choose(menu.rows[1])
    case .cancelled:
        menu.choose(menu.rows[1])
        try write("ROLLBACK")
        try await Task.sleep(for: .milliseconds(150))
        #expect(menu.selected == a.id && menu.requested == nil)
    case .newProcess:
        process = DesktopProcess(pid: process.pid, launch: process.launch.addingTimeInterval(1))
        await menu.refreshActivity()
        #expect(menu.selected == nil)
        try write("ROLLBACK")
    case .timeout:
        for _ in 0..<150 where menu.selection != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(menu.selection == nil && menu.notice != nil)
        try write("ROLLBACK")
    }
    #expect(!quit && db.current == a)
    #expect(await menu.prepareToQuit())
    await job.value
}

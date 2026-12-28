import AppKit
import SQLite3

enum Activity: Equatable, Sendable {
    case clear, busy, unknown

    static func read(home: URL, since: Date, poll: LocalQuery.Poll? = nil) -> Activity {
        let url = home.appending(path: "sqlite/codex.db")
        let sql = "SELECT 1 FROM active_chat_turns WHERE observed_at_ms >= ? LIMIT 1"
        return LocalQuery.read(url, sql, since: since, poll: poll) { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return Activity.busy
            case SQLITE_DONE: return .clear
            default: return .unknown
            }
        } ?? .unknown
    }
}

struct DesktopProcess: Equatable, Sendable {
    let pid: pid_t
    let launch: Date
}

enum DesktopState: Equatable, Sendable {
    case closed, running(DesktopProcess), unknown
}

enum RestartPhase: Equatable {
    case checking, ready, blocked, open, opening, connected
    var pending: Bool { self != .connected }
}

struct DesktopSession: Equatable, Sendable {
    let process: DesktopProcess
    let owner: QuotaLink?
}

struct Route: Equatable, Sendable {
    let thread: String
    private var id: String? { UUID(uuidString: thread)?.uuidString.lowercased() }
    var arguments: [String] { id.map { ["codex://threads/" + $0] } ?? [] }
    var wakeURL: URL? { id.flatMap { URL(string: "codex://threads/wake/" + $0) } }

}

@MainActor struct Desktop {
    let state: () -> DesktopState
    let check: (URL, Date) async -> Activity
    let quit: (DesktopProcess, URL) throws -> Bool
    let launch: (URL, Route?) async throws -> pid_t
    var wake: (DesktopSession, Route) async throws -> Void = { _, _ in throw Issue.provider }
    var pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(200)) }
    var checkSignature: @Sendable () async -> Bool = { true }
    var attached: (DesktopProcess, URL) -> Bool = { _, _ in false }
    var released: () -> Bool = { true }
    var home = defaultHome
    var userData = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Codex")

    static let appURL = URL(fileURLWithPath: "/Applications/ChatGPT.app").resolvingSymlinksInPath()
    static var defaultHome: URL {
        sharedHome(configured: ProcessInfo.processInfo.environment["CODEX_HOME"])
    }

    static func sharedHome(configured: String?) -> URL {
        // Older previews could pass a per-account login directory down to their children.
        if let configured, !configured.isEmpty {
            let home = URL(fileURLWithPath: configured).resolvingSymlinksInPath()
            if !home.lastPathComponent.hasPrefix("Usage-")
                || home.deletingLastPathComponent().path != LocalFiles.support.resolvingSymlinksInPath().path
            {
                return home
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex").resolvingSymlinksInPath()
    }

    enum CloseResult { case closed, busy, declined }

    func close(_ source: DesktopSession, whileCurrent: () -> Bool) async throws -> CloseResult {
        let expected = DesktopState.running(source.process)
        guard state() == expected else { return .declined }
        let activity = await check(home, source.process.launch)
        guard activity == .clear else { return activity == .busy ? .busy : .declined }
        // The renderer can publish a new task after the first read.
        async let trusted = checkSignature()
        try await pause()
        guard await trusted, !Task.isCancelled, state() == expected, attached(source.process, home),
            whileCurrent()
        else { return .declined }
        do {
            guard try quit(source.process, home) else { return .declined }
        } catch Issue.busy { return .busy }
        for _ in 0..<100 {
            switch state() {
            case .closed: if released() { return .closed }
            case expected: break
            default: return .declined
            }
            try await pause()
        }
        return .declined
    }

    static func live(installation: Installation) -> Self {
        let attachment = NativeAttachment(engine: installation.engine, desktop: installation.desktop)
        let userData = FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Library/Application Support/Codex")
        let home = defaultHome
        let environment = [
            "CODEX_HOME": home.path, "CODEX_SQLITE_HOME": home.path, "CODEX_ELECTRON_USER_DATA_PATH": userData.path,
        ]
        var children = [pid_t]()
        func apps() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).filter {
                !$0.isTerminated
            }
        }
        func identify(_ app: NSRunningApplication) -> DesktopProcess? {
            guard app.bundleURL?.resolvingSymlinksInPath().path == appURL.path,
                app.isFinishedLaunching, let date = app.launchDate
            else { return nil }
            return DesktopProcess(pid: app.processIdentifier, launch: date)
        }
        return Self(
            state: {
                let list = apps()
                if list.isEmpty { return .closed }
                guard list.count == 1, let app = identify(list[0]) else { return .unknown }
                return .running(app)
            },
            check: { home, since in
                await Task.detached(priority: .userInitiated) {
                    for _ in 0..<3 {
                        let poll = LocalQuery.Poll()
                        let value = Activity.read(home: home, since: since, poll: poll)
                        if !poll.locked { return value }
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    return Activity.read(home: home, since: since)
                }.value
            },
            quit: { owner, home in
                let list = apps()
                guard list.count == 1, identify(list[0]) == owner else { return false }
                let engines = attachment.enginePIDs(owner, home)
                guard !engines.isEmpty else { return false }
                switch Activity.read(home: home, since: owner.launch) {
                case .busy: throw Issue.busy
                case .unknown: return false
                case .clear:
                    guard list[0].terminate() else { return false }
                    children = engines
                    return true
                }
            },
            launch: { _, route in
                _ = try await Installation.verified(at: appURL)
                guard apps().isEmpty else { throw Issue.busy }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.allowsRunningApplicationSubstitution = false
                config.environment = environment
                config.arguments = route?.arguments ?? []
                let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
                return app.processIdentifier
            },
            wake: { session, route in
                let list = apps()
                guard list.count == 1, identify(list[0]) == session.process,
                    attachment.matches(session.process, home), let url = route.wakeURL
                else { throw Issue.provider }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.allowsRunningApplicationSubstitution = false
                config.environment = environment
                let receiver = try await NSWorkspace.shared.open(
                    [url], withApplicationAt: appURL, configuration: config)
                guard receiver.processIdentifier == session.process.pid else { throw Issue.provider }
            },
            checkSignature: { (try? await Installation.verified(at: appURL)) != nil },
            attached: attachment.matches,
            released: {
                children.removeAll { kill($0, 0) == -1 && errno == ESRCH }
                return children.isEmpty
            }, home: home)
    }
}

extension Activity {
    static func agrees(home: URL, since: Date, with link: QuotaLink, poll: LocalQuery.Poll? = nil) -> Bool {
        let sql = """
            SELECT DISTINCT user_id, account_id FROM active_chat_turns
            WHERE observed_at_ms >= ? LIMIT 2
            """
        let database = home.appending(path: "sqlite/codex.db")
        guard FileManager.default.fileExists(atPath: database.path) else { return true }
        return LocalQuery.read(database, sql, since: since, poll: poll) { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return true
            case SQLITE_ROW:
                guard let user = sqlite3_column_text(stmt, 0), let workspace = sqlite3_column_text(stmt, 1) else {
                    return false
                }
                return String(cString: user) == link.user && String(cString: workspace) == link.workspace
                    && sqlite3_step(stmt) == SQLITE_DONE
            default: return false
            }
        } ?? false
    }

    static func queueClear(home: URL, thread: String) -> Bool {
        guard let id = UUID(uuidString: thread)?.uuidString.lowercased() else { return false }
        let db = home.appending(path: "queue_1.sqlite")
        guard FileManager.default.fileExists(atPath: db.path) else { return true }
        return LocalQuery.read(db, "SELECT 1 FROM queued_items WHERE thread_id=? LIMIT 1", thread: id) {
            sqlite3_step($0) == SQLITE_DONE
        } ?? false
    }
}

@testable import Relay
import CryptoKit
import Foundation
import SQLite3
import Testing

@Suite(.serialized) @MainActor struct NativeHandoffTests {
    private enum Fault: CaseIterable {
        case none, nonFileStore, busy, approval, untrusted, dutyChanged, cancelled, cancelledDuringCheck, retarget,
            refused, declined,
            wrongHome, rotatedBeforeExit, rotatedDuringLaunch,
            wrongProcess, wrong, noEngine, unknown, returning, loginFailed, newWork, launch, readError, silentExit,
            bothFailed, pendingAtSource, lateQueue, differentWorkspace, alreadyClosed,
            queuedDuringQuit, queueAfterNavigation
    }

    @Test(arguments: Fault.allCases)
    private func handoff(_ fault: Fault) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Accounts(root: root)
        let cli = root.appending(path: "test-account")
        let read = #"""
            #!/usr/bin/python3 -B
            import json, os, sys
            assert os.getcwd() == os.environ["CODEX_HOME"] == os.environ["CODEX_SQLITE_HOME"]
            for line in sys.stdin:
                req=json.loads(line)
                if req["method"]=="initialized": continue
                if req["method"]=="initialize": result={}
                elif req["method"]=="config/read":result={"config":{"cli_auth_credentials_store":"keyring" if os.path.exists("use-keyring") else "file"}}
                elif req["method"]=="account/rateLimits/read":
                    with open("auth.json") as f: account=json.load(f)
                    result={"accountId":account["workspaceRouting"]["chatgptAccountId"],"rateLimits":{}}
                else:
                    assert req["method"]=="account/read" and req["params"]=={"refreshToken":False}
                    with open("auth.json") as f: result=json.load(f)
                print(json.dumps({"id":req["id"],"result":result}),flush=True)
            """#
        try LocalFiles.write(Data(read.utf8), at: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let quota = QuotaSession(root: root, cli: cli)
        let shared = root.appending(path: "team")
        try LocalFiles.directory(shared)
        let a = try usageLink("a"), b = try usageLink("b"), c = try usageLink("c")
        func directory(_ link: QuotaLink) -> URL { link == a ? shared : quota.location(link.folder) }
        let key = "electron-renderer-content-owner"
        let queuedThread = UUID().uuidString.lowercased()
        func record(_ link: QuotaLink, stale: Bool = false, queued: Bool = false) throws {
            let id = try JSONEncoder().encode([link.user, link.workspace])
            let owner = SHA256.hash(data: id).map { String(format: "%02x", $0) }.joined()
            let home = shared
            var obj: [String: Any] = [
                key: owner,
                "electron-owner-atoms:" + owner: [
                    "local-document-identity": [
                        "userId": link.user, "accountId": link.workspace, "accountUserId": "local",
                        "requestUserId": "local",
                    ]
                ],
            ]
            if !stale {
                obj["environment-catalog-cache-v2"] = [
                    "userId": link.user, "accountId": link.workspace,
                    "refreshedAt": Int64(Date().timeIntervalSince1970 * 1000), "failures": 0, "revision": 2,
                ]
            }
            if queued { obj["queued-follow-ups"] = ["thread": ["item"]] }
            if fault == .queuedDuringQuit || fault == .queueAfterNavigation {
                var scope = obj["electron-owner-atoms:" + owner] as? [String: Any] ?? [:]
                scope["desktop-last-route-v1"] = ["route": "/local/" + queuedThread]
                obj["electron-owner-atoms:" + owner] = scope
                if queued { obj["queued-follow-ups"] = [queuedThread: ["item"]] }
            }
            try LocalFiles.write(
                JSONSerialization.data(withJSONObject: obj), at: home.appending(path: ".codex-global-state.json"))
        }
        for link in [a, b, c] {
            try db.add(link)
            try LocalFiles.directory(directory(link))
            let wrong = fault == .differentWorkspace && link == c
            let captured: JSON = [
                "account": ["type": "chatgpt", "email": .string(link.email)], "userId": .string(link.user),
                "workspaceRouting": ["chatgptAccountId": .string(wrong ? "wrong" : link.workspace)],
            ]
            try LocalFiles.save(captured, at: directory(link).appending(path: "auth.json"))
        }
        try record(a, stale: true, queued: fault == .pendingAtSource)
        let original = directory(a).appending(path: ".codex-global-state.json")
        let before = try Data(contentsOf: original)
        try LocalFiles.directory(quota.location(a.folder))
        try LocalFiles.write(
            Data(contentsOf: shared.appending(path: "auth.json")),
            at: quota.location(a.folder).appending(path: "auth.json"))
        #expect(try Data(contentsOf: original) == before)
        if fault == .nonFileStore { try LocalFiles.write(Data(), at: shared.appending(path: "use-keyring")) }
        try db.select(a.id)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let model = MenuModel(english: true, defaults: defaults)

        let source = DesktopProcess(pid: 27100, launch: Date().addingTimeInterval(-5))
        var state: DesktopState = fault == .alreadyClosed ? .closed : .running(source)
        var currentHome = shared
        var events = [String]()
        var passes = 0
        var activity: Activity =
            [.busy, .approval, .retarget, .cancelled].contains(fault) ? .busy : (fault == .unknown ? .unknown : .clear)
        func attached(_ process: DesktopProcess, _ profile: URL) -> Bool {
            guard state == .running(process), currentHome.path == profile.path else { return false }
            if process != source && fault == .noEngine { return false }
            return true
        }
        var onPause: (() -> Void)?
        var prior = a
        let desktop = Desktop(
            state: { state }, check: { _, _ in activity },
            quit: { process, profile in
                if fault == .wrong && process != source {
                    #expect(state == .running(process) && currentHome == shared)
                    events.append("quitBad")
                    state = .closed
                    return true
                }
                #expect(state == .running(process) && db.current == prior)
                #expect(currentHome == shared)
                guard activity == .clear else { throw Relay.Issue.busy }
                events.append("quit")
                // Input can be persisted after the final pre-quit check but before the engine exits.
                if fault == .queuedDuringQuit {
                    try record(a, queued: true)
                    let snapshot = try OwnerSnapshot.read(shared)
                    try #require(snapshot.route == queuedThread && snapshot.hasPendingInput(queuedThread))
                }
                if fault == .queueAfterNavigation {
                    let owner = try #require(OwnerSnapshot.digest(a.id))
                    try LocalFiles.save([key: owner], at: original)
                    var writer: OpaquePointer?
                    defer { sqlite3_close(writer) }
                    try #require(sqlite3_open(shared.appending(path: "queue_1.sqlite").path, &writer) == SQLITE_OK)
                    let sql =
                        "CREATE TABLE queued_items(thread_id TEXT); INSERT INTO queued_items VALUES('\(queuedThread)')"
                    try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
                }
                if fault == .rotatedBeforeExit {
                    let input = shared.appending(path: "auth.json")
                    try LocalFiles.write(Data(contentsOf: input), at: input)
                }
                if fault == .refused { activity = .busy; return false }
                if fault != .declined { state = .closed }
                return true
            },
            launch: { profile, route in
                #expect(state == .closed && db.current == prior && model.committing && profile == shared)
                let payload = try LocalFiles.read(JSON.self, at: shared.appending(path: "auth.json"))
                let link = try #require([a, b, c].first { payload["userId"].text == $0.user })
                try link.matches(payload)
                events.append(link.user.suffix(1).uppercased())
                if fault == .bothFailed || (fault == .launch && link == c) { throw Relay.Issue.provider }
                let app = DesktopProcess(pid: link == a ? 27102 : 27101, launch: Date().addingTimeInterval(-1))
                state = .running(app)
                currentHome = shared
                switch fault {
                case .rotatedDuringLaunch where link == c:
                    try LocalFiles.save(payload, at: shared.appending(path: "auth.json"))
                    state = .closed
                case .silentExit where link == c: state = .closed
                case .wrongHome: currentHome = directory(b)
                case .readError: throw Relay.Issue.unavailable
                case .wrongProcess: state = .running(source)
                case .returning: try record(link, stale: true)
                case .wrong where link == c:
                    try LocalFiles.save([key: "other"], at: currentHome.appending(path: ".codex-global-state.json"))
                default: try record(link)
                }
                return app.pid
            },
            pause: {
                passes += 1
                let job = onPause
                onPause = nil
                job?()
                await Task.yield()
            }, checkSignature: { fault != .untrusted }, attached: attached, home: shared)
        model.configure(db, quota: quota, desktop: desktop)
        await model.refreshActivity()
        func choose(_ link: QuotaLink) {
            model.choose(model.rows.first { $0.id == link.id }!)
        }
        onPause = {
            #expect(events.isEmpty && db.current == a)
            switch fault {
            case .cancelled, .cancelledDuringCheck: choose(a); #expect(model.requested == nil)
            case .retarget:
                #expect(model.requested == b.id)
                choose(c)
                #expect(model.requested == c.id)
                activity = .clear
            case .busy, .approval:
                #expect(model.requested == c.id && !model.committing)
                if fault == .approval {
                    onPause = {
                        #expect(events.isEmpty && !model.committing)
                        activity = .clear
                    }
                } else {
                    activity = .clear
                }
            case .lateQueue: try? record(a, queued: true)
            case .dutyChanged: state = .running(.init(pid: source.pid, launch: Date()))
            case .newWork:
                activity = .busy
                onPause = { activity = .clear }
            default: break
            }
        }
        if fault == .alreadyClosed {
            try db.select(c.id)
            prior = c
            model.openDesktop()
        } else {
            #expect(model.displayedID == a.id)
            choose(fault == .retarget ? b : c)
            #expect(model.displayedID == a.id)
            #expect(model.requested == (fault == .retarget ? b.id : c.id))
        }
        if fault == .loginFailed { db.recordIdentity(c.id, matches: false) }
        let job = try #require(model.selection)
        await job.value
        await model.selection?.value
        switch fault {
        case .queuedDuringQuit, .queueAfterNavigation:
            #expect(events == ["quit", "A"])
            #expect(db.current == a && model.displayedID == a.id)
            #expect(db.state.exchange == nil)
        case .alreadyClosed: #expect(events == ["C"] && model.displayedID == c.id)
        case .none, .busy, .approval, .returning, .retarget, .newWork:
            #expect(events == ["quit", "C"] && model.displayedID == c.id && db.current == c)
            #expect(db.state.exchange?.folder == c.folder)
        case .refused, .declined: #expect(events == ["quit"] && model.selected == a.id)
        case .rotatedBeforeExit: #expect(events == ["quit", "A"] && model.selected == a.id)
        case .launch, .silentExit, .rotatedDuringLaunch:
            #expect(events == ["quit", "C", "A"] && model.selected == a.id)
        case .bothFailed: #expect(events == ["quit", "C", "A"] && model.selected == nil)
        case .wrong: #expect(events == ["quit", "C", "quitBad", "A"] && model.selected == a.id)
        case .readError, .wrongHome, .wrongProcess, .noEngine:
            #expect(events == ["quit", "C"])
            if fault != .readError { #expect(model.displayedID != c.id) }
        default: #expect(events.isEmpty && db.current == a)
        }
        #expect(!model.committing && model.requested == nil)
        if fault == .none {
            for (owner, destination) in [(c, b), (b, a), (a, c)] {
                prior = owner
                choose(destination)
                await model.selection?.value
                #expect(model.selected == destination.id && db.current == destination)
                #expect(db.state.accounts == [a, b, c])
            }
            #expect(events == ["quit", "C", "quit", "B", "quit", "A", "quit", "C"])
            let handoff = NativeHandoff(db: db, quota: quota, desktop: desktop)
            for item in [a, b, c] { _ = try await handoff.sessions(for: item).read(item) }
            state = .closed
            try await handoff.restoreIfClosed(c.id)
            #expect(db.state.exchange == nil)
            try a.matches(LocalFiles.read(JSON.self, at: shared.appending(path: "auth.json")))
            for item in [a, b, c] { _ = try await quota.read(item) }

        }
        #expect(await model.prepareToQuit())
    }

}

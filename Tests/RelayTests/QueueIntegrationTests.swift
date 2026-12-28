import Foundation
import Testing
@testable import Relay

// Scripts/test.sh confines the signed CLI to loopback and disposable homes.
// We issue the owner's wake RPC directly. No Desktop process participates.
private let queueUpstream = #"""
    import base64, json, os, pathlib, time, sys, threading
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    os.umask(0o077)
    tokens = {}
    batch = threading.Barrier(int(sys.argv[1]), timeout=12)
    resumed = threading.Barrier(int(sys.argv[3]), timeout=12)
    class Model(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *args): pass
        def reply(self, status, body, mime="application/json"):
            self.send_response(status)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(body.encode())))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body.encode())
        def do_GET(self):
            owner = tokens.get(self.headers.get("Authorization"))
            if owner and self.path.split("?")[0].endswith("/accounts/check"):
                account = dict(id="space-"+owner, plan_type="pro", account_routing_override="NO_CONSTRAINT",
                               workspace_backend_origin="https://127.0.0.1:"+str(self.server.server_port))
                return self.reply(200, json.dumps(dict(accounts=[account])))
            if owner and self.path.split("?")[0].endswith("/usage"):
                allowed = owner == "B"
                window = dict(used_percent=12 if allowed else 100, limit_window_seconds=18000,
                              reset_after_seconds=3600, reset_at=int(time.time())+3600)
                with open("quotas", "a") as log: log.write(owner)
                return self.reply(200, json.dumps(dict(account_id="space-"+owner, user_id="test-"+owner,
                    plan_type="pro", rate_limit=dict(allowed=allowed, limit_reached=not allowed, primary_window=window))))
            self.reply(426 if self.headers.get("Upgrade") else 404, "{}")
        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if not self.path.split("?")[0].endswith("/responses"): return self.send_error(404)
            owner = tokens.get(self.headers.get("Authorization"))
            if not owner or self.headers.get("ChatGPT-Account-Id") != "space-"+owner: return self.send_error(401)
            with open("owners", "a") as log: log.write(owner)
            session = self.headers.get("session-id") or self.headers.get("session_id")
            with open("routes", "a") as log: print(owner+":"+str(session), file=log)
            if owner == "A":
                batch.wait()
                if batch.parties > 1:
                    deadline = time.monotonic()+12
                    gate = "release-"+session if pathlib.Path("staggered").exists() else "release"
                    while not pathlib.Path(gate).exists():
                        assert time.monotonic() < deadline
                        time.sleep(.01)
                body = json.dumps(dict(error=dict(type="usage_limit_reached", message="Test only",
                    plan_type="pro", resets_at=int(time.time())+60, resets_in_seconds=60)))
                self.reply(429, body)
            else:
                resumed.wait()
                item = dict(type="message", id="msg_1", role="assistant", status="completed",
                            content=[dict(type="output_text", text="Resumed", annotations=[])])
                events = [dict(type="response.output_item.done", output_index=0, item=item),
                          dict(type="response.completed", response=dict(id="resp_1", output=[item], status="completed"))]
                body = "".join("data: "+json.dumps(e)+"\n\n" for e in events)
                self.reply(200, body, "text/event-stream")
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        url = "http://127.0.0.1:" + str(server.server_port)
        for name in "AB":
            home = pathlib.Path(name if name == "A" else sys.argv[2])
            auth = dict(chatgpt_user_id="test-"+name, chatgpt_account_id="space-"+name, chatgpt_plan_type="pro")
            claims = {"https://api.openai.com/auth":auth, "email":"demo@example.invalid", "exp":int(time.time())+3600}
            token = "LOCAL-ONLY."+base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")+".TEST"
            tokens["Bearer "+token] = name
            credentials = dict(access_token=token, id_token=token, refresh_token="TEST", account_id="space-"+name)
            (home/"auth.json").write_text(json.dumps(dict(auth_mode="chatgpt", tokens=credentials,
                last_refresh=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))))
            config = dict(chatgpt_base_url=url, openai_base_url=url+"/v1", model="gpt-6.3-astra", web_search="disabled")
            config.update({"features.shell_snapshot":False, "features.memories":False})
            (home/"config.toml").write_text("".join(k+"="+json.dumps(v)+"\n" for k,v in config.items()))
        print("ready", flush=True)
        server.serve_forever()
    """#

private func queueModel(_ dir: URL, other: URL, count: Int, eligible: Int = 1) throws -> (
    ready: @Sendable () async throws -> Void, stop: @Sendable () -> Void
) {
    let model = Process(), output = Pipe()
    model.currentDirectoryURL = dir
    model.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    model.arguments = ["-I", "-B", "-c", queueUpstream, String(count), other.lastPathComponent, String(eligible)]
    model.standardOutput = output
    let stopped = DispatchSemaphore(value: 0)
    model.terminationHandler = { _ in stopped.signal() }
    try model.run()
    return (
        {
            var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
            try #require(try await lines.next() == "ready")
        },
        {
            if model.isRunning { model.terminate() }
            #expect(stopped.wait(timeout: .now() + .seconds(3)) == .success)
        }
    )
}

private func queueHistory(_ client: AppServer.Client, _ thread: JSON, count: Int) async throws -> [JSON] {
    while true {  // Bounded by AppServer.run's timeout.
        let page = try await client.call(
            "thread/turns/list", ["threadId": thread, "itemsView": "full", "sortDirection": "asc"])
        let rows = try #require(page["data"].items)
        if rows.count >= count && rows.last?["completedAt"].integer != nil { return rows }
        try await Task.sleep(for: .milliseconds(25))
    }
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RELAY_ENGINE_TEST"] == "1"), .serialized,
    arguments: ["Continue", "继续", "rollback"])
func signedEngineQueueHandoff(scenario: String) async throws {
    let home = try #require(ProcessInfo.processInfo.environment["HOME"])
    try #require(home.hasPrefix("/private/tmp/RelayTests-"))
    let engine = try Installation(appURL: URL(fileURLWithPath: "/Applications/ChatGPT.app")).engine
    let dir = URL(fileURLWithPath: home).appending(path: UUID().uuidString)
    try LocalFiles.directory(dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let shared = dir.appending(path: "A")
    let other = dir.appending(path: "B")
    try LocalFiles.directory(shared)
    try LocalFiles.directory(other)
    let model = try queueModel(dir, other: other, count: 1)
    defer { model.stop() }
    try await model.ready()
    let a = AppServer(executable: engine, home: shared)
    let b = a
    let target = try usageLink("B")
    let history = NativeTurns(
        home: shared, profile: dir, accountID: try usageLink("A").id, since: Date())
    let revoke = scenario == "rollback"
    let chinese = scenario != "Continue"
    let original = try await a.run(timeout: .seconds(15)) { client in
        try usageLink("A").matches(await client.call("account/read", ["refreshToken": false]))
        let start = try await client.call(
            "thread/start",
            [
                "cwd": .string(dir.path), "sandbox": "read-only", "approvalPolicy": "on-request",
                "historyMode": "paginated", "threadSource": "user",
            ])
        let id = try #require(start["thread"]["id"].text)
        let turn = try await client.call(
            "turn/start", ["threadId": .string(id), "input": [["type": "text", "text": "Synthetic request"]]])
        let rows = try await queueHistory(client, .string(id), count: 1)
        try #require(rows.count == 1 && rows[0]["status"] == "failed")
        try #require(rows[0]["error"]["codexErrorInfo"] == "usageLimitExceeded")
        try #require(rows[0]["id"] == turn["turn"]["id"])
        return ContinuationQueue(threadID: id, turnID: try #require(rows[0]["id"].text), chinese: chinese)
    }
    let failed = FailedTurn(threadID: original.threadID, turnID: original.turnID)
    try #require(history.latestFailure(for: failed))
    try #require(Activity.queueClear(home: shared, thread: failed.threadID))
    let thread = JSON.string(original.threadID)
    let input: JSON = [["type": "text", "text": chinese ? "继续" : "Continue", "text_elements": []]]
    let owners = dir.appending(path: "owners")
    func exchange() throws {
        try #require(
            renamex_np(
                shared.appending(path: "auth.json").path, other.appending(path: "auth.json").path, UInt32(RENAME_SWAP))
                == 0)
    }
    try exchange()
    try await b.run(timeout: .seconds(25)) { owner in
        try target.matches(await owner.call("account/read", ["refreshToken": false]))
        let pid = try #require(try await owner.call("server/diagnostics", [:])["process"]["id"].integer)
        try #require(try await owner.call("thread/loaded/list", [:])["data"] == [])
        let resume: JSON = ["threadId": thread, "excludeTurns": true]
        if scenario == "Continue" {
            _ = try await owner.call("thread/resume", resume)
            try #require(try await owner.call("thread/loaded/list", [:])["data"] == [thread])
        }

        // The queue writer is an independent signed process. It must never run the thread.
        let ready = AsyncStream.makeStream(of: JSON.self)
        async let writing: Void = b.run(timeout: .seconds(10)) { writer in
            defer { ready.continuation.finish() }
            let writerPID = try #require(try await writer.call("server/diagnostics", [:])["process"]["id"].integer)
            try #require(writerPID != pid)
            try #require(try await writer.enqueueContinuation(original, for: target))
            #expect(try await !writer.enqueueContinuation(original, for: target))
            let page = try await writer.call("thread/queue/list", ["threadId": thread])
            let item = try #require(page["data"].items?.first)
            try #require(page["data"] == [item] && item["input"] == input)
            try #require(item["clientUserMessageId"].nonempty != nil)
            try #require(try await writer.call("thread/loaded/list", [:])["data"] == [])
            ready.continuation.yield(item)
            if !revoke {
                while try await !writer.queueIsEmpty(threadID: original.threadID) {
                    try await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        var stream = ready.stream.makeAsyncIterator()
        let queued = try #require(await stream.next())
        try #require(try String(contentsOf: owners, encoding: .utf8) == "A")
        let page = try await owner.call("thread/queue/list", ["threadId": thread, "limit": 1])
        try #require(page["data"] == [queued] && page["nextCursor"] == .null)
        #expect(!Activity.queueClear(home: shared, thread: failed.threadID))
        if revoke { return try await writing }
        let resumed = try await owner.call("thread/resume", resume)
        try #require(resumed["thread"]["id"] == thread)
        try await writing
        let rows = try await queueHistory(owner, thread, count: 2)
        try #require(rows.count == 2)
        #expect(rows[0]["id"].text == original.turnID && rows[0]["status"] == "failed")
        #expect(rows[1]["status"] == "completed" && rows[1]["id"] != rows[0]["id"])
        let items = try #require(rows[1]["items"].items)
        try #require(items.count == 2 && items[0]["type"] == "userMessage")
        #expect(items[0]["clientId"] == queued["clientUserMessageId"] && items[0]["content"] == input)
        #expect(items[1]["text"] == "Resumed")
        #expect(try await owner.queueIsEmpty(threadID: original.threadID))
    }
    if revoke {
        // The B owner exited without waking the queued item. Revoke it before A can reopen.
        try await b.run(timeout: .seconds(10)) { reader in
            try #require(try await !reader.queueIsEmpty(threadID: original.threadID))
            try await reader.removeContinuation(original)
            try #require(try await reader.queueIsEmpty(threadID: original.threadID))
        }
    }
    if revoke { try exchange() }
    try await a.run(timeout: .seconds(10)) { cold in
        try #require(try await cold.queueIsEmpty(threadID: original.threadID))
        _ = try await cold.call("thread/resume", ["threadId": thread, "excludeTurns": true])
        let rows = try await queueHistory(cold, thread, count: revoke ? 1 : 2)
        #expect(rows.count == (revoke ? 1 : 2))
        #expect(rows[0]["id"].text == original.turnID && rows[0]["status"] == "failed")
    }
    #expect(try String(contentsOf: owners, encoding: .utf8) == (revoke ? "A" : "AB"))
    #expect(Activity.queueClear(home: shared, thread: failed.threadID))
    #expect(history.latestFailure(for: failed) == revoke)
}

// The renderer and process lifecycle are test doubles. The menu, handoff, quota
// lookup, queue writer, and both signed stdio owners run their normal code.
private struct LimitCase: Sendable {
    let failed: FailedTurn
    let effort, prompt, message: String
    var id: String { failed.threadID }
    var thread: JSON { .string(id) }

    func resume(_ client: AppServer.Client) async throws {
        let state = try await client.call("thread/resume", ["threadId": thread, "excludeTurns": true])
        try #require(state["thread"]["id"] == thread)
        #expect(state["reasoningEffort"].text == effort)
    }

    func verify(_ client: AppServer.Client, ticket: JSON?) async throws {
        let rows = try await queueHistory(client, thread, count: ticket == nil ? 1 : 2)
        try #require(rows.count == (ticket == nil ? 1 : 2))
        try #require(rows[0]["id"].text == failed.turnID && rows[0]["status"] == "failed")
        try #require(rows[0]["error"]["codexErrorInfo"] == "usageLimitExceeded")
        let original = try #require(rows[0]["items"].items?.first)
        #expect(original["clientId"].text == message)
        #expect(original["content"].items?.first?["text"].text == prompt)
        try #require(try await client.queueIsEmpty(threadID: id))
        guard let ticket else { return }
        #expect(rows[1]["status"] == "completed" && rows[1]["id"] != rows[0]["id"])
        let items = try #require(rows[1]["items"].items)
        try #require(items.count == 2 && items[0]["type"] == "userMessage")
        #expect(items[0]["clientId"] == ticket["clientUserMessageId"] && items[0]["content"] == ticket["input"])
        #expect(items[1]["text"] == "Resumed")
    }
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RELAY_ENGINE_TEST"] == "1"), .serialized,
    arguments: ["duplicate", "observed", "pending", "staggered", "partial"])
@MainActor func signedEngineMenuRecovery(scenario: String) async throws {
    let home = try #require(ProcessInfo.processInfo.environment["HOME"])
    try #require(home.hasPrefix("/private/tmp/RelayTests-"))
    let engine = try Installation(appURL: URL(fileURLWithPath: "/Applications/ChatGPT.app")).engine
    let root = URL(fileURLWithPath: home).appending(path: UUID().uuidString)
    let db = try Accounts(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let quota = QuotaSession(root: root, cli: engine)
    let a = try usageLink("A"), b = try usageLink("B")
    let shared = root.appending(path: "A"), other = quota.location(b.folder)
    for (link, dir) in [(a, shared), (b, other)] {
        try db.add(link)
        try LocalFiles.directory(dir)
        let digest = try #require(OwnerSnapshot.digest(link.id))
        try LocalFiles.save(
            ["electron-renderer-content-owner": digest], at: dir.appending(path: ".codex-global-state.json"))
    }
    let efforts = ["xhigh", "persistent", "persistent"]
    let monitored = scenario != "duplicate"
    let pending = scenario == "pending"
    let partial = scenario == "partial"
    let staggered = scenario == "staggered" || partial
    if staggered { try LocalFiles.write(Data(), at: root.appending(path: "staggered")) }
    let count = efforts.count - (pending || partial ? 1 : 0)
    let model = try queueModel(root, other: other, count: efforts.count, eligible: count)
    defer { model.stop() }
    try await model.ready()
    let source = DesktopProcess(pid: 7001, launch: Date())
    let reader = NativeTurns(home: shared, profile: root, accountID: a.id, since: source.launch)
    let origin = AppServer(executable: engine, home: shared)
    let destination = AppServer(executable: engine, home: shared)
    let started = AsyncStream.makeStream(of: [LimitCase].self)
    let initial = Task {
        defer { started.continuation.finish() }
        try await origin.run(timeout: .seconds(25)) { client in
            try a.matches(await client.call("account/read", ["refreshToken": false]))
            var tasks = [LimitCase]()
            for (i, effort) in efforts.enumerated() {
                let start = try await client.call(
                    "thread/start",
                    [
                        "cwd": .string(root.path), "sandbox": "read-only", "approvalPolicy": "on-request",
                        "historyMode": "paginated", "threadSource": "user",
                    ])
                let id = try #require(start["thread"]["id"].text)
                let prompt = "Test \(i)", message = UUID().uuidString.lowercased()
                let result = try await client.call(
                    "turn/start",
                    [
                        "threadId": .string(id), "effort": .string(effort), "clientUserMessageId": .string(message),
                        "input": [["type": "text", "text": .string(prompt)]],
                    ])
                let turn = try #require(result["turn"]["id"].text)
                tasks.append(
                    LimitCase(
                        failed: FailedTurn(threadID: id, turnID: turn),
                        effort: effort, prompt: prompt, message: message))
            }
            started.continuation.yield(tasks)
            for task in tasks { try await task.verify(client, ticket: nil) }
        }
    }
    defer { initial.cancel() }
    var stream = started.stream.makeAsyncIterator()
    let cases = try #require(await stream.next())
    let ids = Set(cases.map(\.id))
    let eligible = pending ? ids.subtracting([cases[1].id]) : (partial ? ids.subtracting([cases[0].id]) : ids)
    let front = monitored ? cases[2].id : nil
    let activity = shared.appending(path: "sqlite/codex.db")
    let fixture = try TurnFiles(root)
    if let front {
        let digest = try #require(OwnerSnapshot.digest(a.id))
        let expected: JSON = [
            "electron-renderer-content-owner": .string(digest),
            "electron-owner-atoms:" + digest: ["desktop-last-route-v1": .string("/local/" + front)],
            "queued-follow-ups": pending ? [cases[1].id: [["text": "Unsent"]]] : [:],
        ]
        try LocalFiles.save(expected, at: shared.appending(path: ".codex-global-state.json"))
        try LocalFiles.directory(activity.deletingLastPathComponent())
        let stamp = Int64(Date.now.timeIntervalSince1970 * 1000)
        let records = cases.map { "('\(root.path)','test-A','space-A','\($0.id)','test',\(stamp))" }
        try fixture.write(
            activity,
            """
            PRAGMA journal_mode=WAL;
            CREATE TABLE active_chat_turns(profile TEXT, user_id TEXT, account_id TEXT, thread_id TEXT,
                                           launch_id TEXT, observed_at_ms INTEGER);
            INSERT INTO active_chat_turns VALUES \(records.joined(separator: ","));
            """)
        try #require(reader.read()?.threadIDs == ids)
    }
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let menu = MenuModel(english: false, defaults: defaults)
    var app = DesktopState.running(source)
    let directory = shared
    var busy = true
    var quits = 0, launches = 0, wakes = [String]()
    let routes = AsyncStream.makeStream(of: String.self)
    var service: Task<[String: JSON], Error>?
    let desktop = Desktop(
        state: { app }, check: { _, _ in busy ? .busy : .clear },
        quit: { process, profile in
            try #require(!busy && process == source && profile == shared && menu.displayedID == a.id)
            quits += 1
            app = .closed
            return true
        },
        launch: { profile, route in
            try #require(app == .closed && profile == shared && service == nil)
            #expect(route?.thread == front)
            launches += 1
            let ready = AsyncStream.makeStream(of: DesktopProcess.self)
            service = Task {
                defer { ready.continuation.finish() }
                return try await destination.run(timeout: .seconds(40)) { owner in
                    try b.matches(await owner.call("account/read", ["refreshToken": false]))
                    let pid = try #require(try await owner.call("server/diagnostics", [:])["process"]["id"].integer)
                    try #require(try await owner.call("thread/loaded/list", [:])["data"] == [])
                    // Let the front thread be loaded before the writer arrives.
                    if let route {
                        let front = try #require(cases.first { $0.id == route.thread })
                        try #require(try await owner.queueIsEmpty(threadID: front.id))
                        try await front.resume(owner)
                    }
                    ready.continuation.yield(DesktopProcess(pid: pid_t(pid), launch: Date()))
                    var tickets = [String: JSON]()
                    for await id in routes.stream {
                        let task = try #require(cases.first { $0.id == id })
                        let page = try await owner.call("thread/queue/list", ["threadId": task.thread, "limit": 1])
                        let q = try #require(page["data"].items?.first)
                        try #require(page["data"] == [q] && page["nextCursor"] == .null && tickets[id] == nil)
                        try #require(q["input"] == [["type": "text", "text": "继续", "text_elements": []]])
                        try #require(q["clientUserMessageId"].nonempty != nil)
                        tickets[id] = q
                        try await task.resume(owner)
                    }
                    for task in cases { try await task.verify(owner, ticket: tickets[task.id]) }
                    return tickets
                }
            }
            var replies = ready.stream.makeAsyncIterator()
            let target = try #require(await replies.next())
            let digest = try #require(OwnerSnapshot.digest(b.id))
            try LocalFiles.save(
                ["electron-renderer-content-owner": digest], at: shared.appending(path: ".codex-global-state.json"))
            app = .running(target)
            return target.pid
        },
        wake: { connection, route in
            try #require(
                app == .running(connection.process) && connection.owner == b && db.current == b && menu.selected == b.id
            )
            try #require(ids.contains(route.thread) && !wakes.contains(route.thread))
            wakes.append(route.thread)
            if partial && route.thread == cases[0].id { throw Relay.Issue.provider }
            try #require(eligible.contains(route.thread))
            routes.continuation.yield(route.thread)
        }, pause: { try await Task.sleep(for: .milliseconds(2)) },
        attached: { app == .running($0) && directory == $1 }, home: shared, userData: root)
    menu.configure(db, quota: quota, desktop: desktop)
    menu.autoResume = true
    try #require(menu.selected == a.id && db.current == a)
    // The A HTTP requests wait on the same gate until the observer is registered.
    if monitored {
        for _ in 0..<100 where reader.read()?.active.count != efforts.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(reader.read()?.active == Set(cases.map(\.failed)))
        try await Task.sleep(for: .milliseconds(100))
    }
    if staggered {
        for (i, item) in cases.enumerated() {
            try LocalFiles.write(Data(), at: root.appending(path: "release-" + item.id))
            for _ in 0..<200 where !reader.latestFailure(for: item.failed) {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(reader.latestFailure(for: item.failed))
            try fixture.write(activity, "DELETE FROM active_chat_turns WHERE thread_id='\(item.id)'")
            if i == 0 {
                for _ in 0..<200 where menu.lookup == nil { try await Task.sleep(for: .milliseconds(10)) }
                try #require(menu.lookup != nil && reader.read()?.active.count == 2)
            }
            try await Task.sleep(for: .milliseconds(90))
            #expect(quits == 0 && launches == 0)
        }
    } else {
        try LocalFiles.write(Data(), at: root.appending(path: "release"))
    }
    try await initial.value
    try #require(ids.count == efforts.count && cases.allSatisfy { reader.latestFailure(for: $0.failed) })
    if monitored && !staggered {
        try fixture.write(activity, "DELETE FROM active_chat_turns;")
        for _ in 0..<300 where menu.lookup == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(menu.lookup != nil)
    } else if !monitored {
        for _ in 0..<2 {
            for task in cases { menu.recover(task.failed, reader: reader) }
        }
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(quits == 0 && launches == 0 && menu.selected == a.id)
    busy = false
    await menu.lookup?.value
    await menu.selection?.value
    routes.continuation.finish()
    let tickets = try await service?.value ?? [:]
    #expect(await menu.prepareToQuit())
    let quotas = try String(contentsOf: root.appending(path: "quotas"), encoding: .utf8)
    print(
        "menu scenario=\(scenario) failures=\(cases.count) eligible=\(eligible.count) quotas=\(quotas) quits=\(quits) launches=\(launches) wakes=\(wakes.count) tickets=\(tickets.count) notice=\(menu.notice ?? "none")"
    )
    #expect((menu.notice != nil) == partial && db.current == b && menu.selected == b.id)
    #expect(quits == 1 && launches == 1 && quotas == "B")
    let expectedWakes = partial ? ids : eligible
    #expect(Set(wakes) == expectedWakes && wakes.count == expectedWakes.count)
    if partial { #expect(wakes.first == cases[0].id) }
    #expect(Set(tickets.values.compactMap { $0["clientUserMessageId"].text }).count == eligible.count)
    try await destination.run(timeout: .seconds(15)) { audit in
        try b.matches(await audit.call("account/read", ["refreshToken": false]))
        for task in cases {
            try await task.resume(audit)
            try await task.verify(audit, ticket: tickets[task.id])
        }
    }
    let requests = try String(contentsOf: root.appending(path: "routes"), encoding: .utf8).split(separator: "\n")
    for task in cases {
        let owners = requests.filter { $0.hasSuffix(":" + task.id) }.map { $0.prefix(1) }.joined()
        print(
            "effort=\(task.effort) thread=\(task.id) owners=\(owners) queueClear=\(Activity.queueClear(home: shared, thread: task.id))"
        )
        let skip = !eligible.contains(task.id)
        #expect(owners == (skip ? "A" : "AB") && reader.latestFailure(for: task.failed) == skip)
        #expect(Activity.queueClear(home: shared, thread: task.id))
    }
    #expect(requests.count == cases.count + eligible.count)

}
